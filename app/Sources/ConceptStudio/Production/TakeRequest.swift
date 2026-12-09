import ConceptCore
import Foundation
import PrevisCore

struct TakeBeat: Codable, Equatable {
    let text: String
    let frameCount: Int
}

struct TakeRequest: Codable {
    enum SeedPolicy: String, Codable { case fixed, independentRandom }

    let recipeID: ShotRecipe
    let seed: Int
    let expectedFrameCount: Int
    var graph: JSONObject
    var branches: Set<H3CockpitGraph.Branch> = [.manualPrompts]
    var routes: [ShotRoute] = []
    var guideFrames: [Int] = []
    var beats: [TakeBeat] = []
    var reviewedPrompt = ""
    var labels: [String: String] = [:]
    var requestedSeconds: Double?
    var batchCount = 1
    var seedPolicy = SeedPolicy.fixed
    var automaticVRAMProfile = true
    var recipeVersion = 1
    var stage = H3CockpitGraph.Stage.generateOnly
    var fps = FrameGrid.fps
    var submittedPath: String?
    var submittedDigest: String?

    /// Version 1 allowed either recipe at exactly 15 s. Preserve its delivery contract
    /// on frozen receipts, and require the complete movie for either path under automatic selection.
    var requiresContinuousMovie: Bool {
        recipeID == .longTake || (recipeVersion >= 2 && requestedSeconds == ShotRecipe.clipLimit)
    }

    var controls: [String: JSONValue] {
        var result: [String: JSONValue] = [:]
        for (node, entry) in graph.pairs {
            for (input, value) in entry.objectValue?["inputs"]?.objectValue?.pairs ?? []
                where H3CockpitGraph.link(value) == nil {
                result["\(node).\(input)"] = value
            }
        }
        return result
    }
}

extension ShotPlan {
    private static let coverageError = "The saved timing settings cannot cover this duration. Shorten the shot."

    /// MMH3LongTake gives every beat its own window on a single latent. Its window cap rounds
    /// down to an H3 grid point; window size rounds up to a multiple of five video latents.
    func beatFrames(for shot: Shot, graph: H3CockpitGraph) throws -> [Int] {
        guard hasValidDuration(for: shot) else {
            throw StudioError.message(Self.durationError)
        }
        let capAddress = H3CockpitFieldAddress(node: "27", input: "continuity.max_window_seconds")
        let overlapAddress = H3CockpitFieldAddress(node: "27", input: "continuity.overlap_seconds")
        guard let cap = graph.value(at: capAddress, overrides: overrides)?.doubleValue,
              let overlap = graph.value(at: overlapAddress, overrides: overrides)?.doubleValue,
              cap.isFinite, overlap.isFinite, cap >= 1, cap <= 150, (0 ... cap).contains(overlap) else {
            throw StudioError.message("This shot’s saved timing settings are invalid.")
        }
        let latents = (shot.frameCount - 5) / 17 * 5 + 2
        let capLatents = (Int((cap * 24).rounded(.down)) - 5) / 17 * 5 + 2
        let overlapLatents = max(1, Int((overlap * 24 * 5 / 17).rounded(.toNearestOrEven)))
        if latents <= capLatents { return [shot.frameCount] }
        // Older plans could select Long take at exactly 15 s and use a shorter saved window.
        guard duration(for: shot) >= ShotRecipe.clipLimit, capLatents > overlapLatents + 2 else {
            throw StudioError.message(Self.coverageError)
        }
        for count in 2 ... min(shot.frameCount, H3CockpitGraph.manualShotCountRange.upperBound) {
            let required = latents + (count - 1) * overlapLatents
            let roundedWindow = (required + count * 5 - 1) / (count * 5) * 5
            if roundedWindow <= capLatents, roundedWindow - overlapLatents >= 3 {
                let beats = (0 ..< count).map { (shot.frameCount * ($0 + 1)) / count - (shot.frameCount * $0) / count }
                guard Self.windowsCoverBeats(beats, latents: latents, window: roundedWindow, overlap: overlapLatents)
                else {
                    throw StudioError.message(Self.coverageError)
                }
                return beats
            }
        }
        throw StudioError.message(Self.coverageError)
    }

    func request(
        for shot: Shot,
        id: UUID,
        seed: Int,
        inputs: [TakeInput],
        graph: H3CockpitGraph,
        wardrobe: [ShotWardrobe] = []
    ) throws -> TakeRequest {
        let prompt = try renderPrompt(for: shot)
        let reviewed = prompt.text
        let lengths = try beatFrames(for: shot, graph: graph)
        let compiled = manualPrompt(prompt, wardrobe: wardrobe)
        let beats = lengths.map { TakeBeat(text: compiled.beat, frameCount: $0) }
        var effective = overrides
        var active = renderBranches.intersection(Self.allowedBranches)
        active.insert(.manualPrompts)
        // Timing, transport and route fields have exactly one owner, even after opening an edited plan.
        let allowed = Set(Self.advancedFields.compactMap(\.address) + [Self.megapixels, Self.steps, Self.sampler])
        effective = effective.filter { allowed.contains($0.key) }
        effective[.init(node: "15", input: "run_name")] = .string(id.uuidString)
        effective[.init(node: "15", input: "next_free")] = .bool(false)
        effective[.init(node: "71", input: "if_exists")] = .string("error")
        effective[.init(node: "27", input: "continuity")] = .string("one take")
        effective[.init(node: "35", input: "shots_json")] = .string(JSONValue.array(beats.map { beat in
            .object([
                "text": .string(beat.text),
                "seconds": .double(Double(beat.frameCount) / Double(FrameGrid.fps)),
                "seed_offset": .int(0),
            ])
        }).pythonDumps())
        if !compiled.shared.isEmpty, !inputs.contains(where: { $0.role == "refpack" }) {
            let address = H3CockpitFieldAddress(node: "35", input: "reference_sections")
            effective[address] = .string(([effective[address]?.stringValue].compactMap(\.self) + compiled.shared)
                .joined(separator: "\n\n"))
        }
        try applyCanvas(shot, to: &effective)
        try bind(inputs, overrides: &effective, branches: &active)
        let form = H3CockpitGraph.Inputs(
            scene: reviewed,
            seconds: Double(lengths[0]) / Double(FrameGrid.fps),
            shotCount: lengths.count,
            seed: seed
        )
        let nodes = try graph.prompt(for: form, stage: .generateOnly, branches: active, overrides: effective)
        var request = TakeRequest(
            recipeID: recipe(for: shot),
            seed: seed,
            expectedFrameCount: shot.frameCount,
            graph: nodes,
            branches: active,
            routes: routes,
            guideFrames: [0] + shot.guideFrames + [shot.frameCount - 1],
            beats: beats,
            reviewedPrompt: reviewed
        )
        request.recipeVersion = 2
        request.requestedSeconds = duration(for: shot)
        request.seedPolicy = fixedSeed == nil ? .independentRandom : .fixed
        request.automaticVRAMProfile = !self.controls.keys
            .contains { $0 == "50.profile" || $0.hasPrefix("50.profile.") }
        let controls = request.controls
        for field in Self.catalog?.fields ?? [] {
            if let key = field.address?.fieldID, controls[key] != nil { request.labels[key] = field.label }
        }
        return request
    }

    /// MMH3ShotPrompts takes the shared Ref2VA definitions once and each beat's description,
    /// sound and score separately. Keep the complete reviewed text alongside these graph inputs.
    private func manualPrompt(_ prompt: ShotPrompt, wardrobe: [ShotWardrobe]) -> (beat: String, shared: [String]) {
        let worn = Set(wardrobe.map(\.outfitSlug))
        let words = routes.filter {
            $0.method == .text && !worn.contains($0.slug) && !prompt.text.contains($0.description)
        }.map(\.description)
        func action(_ text: String) -> [String] {
            var body = text
            var additions = words
            for outfit in wardrobe {
                if let original = outfit.unassignedSentence, body.contains(original) {
                    body = body.replacingOccurrences(of: original, with: outfit.sentence)
                } else if !body.contains(outfit.sentence) {
                    additions.append(outfit.sentence)
                }
            }
            return additions + [body]
        }
        let sharedKeys = ["subject_definitions", "summary", "retention_analysis"]
        let shared = prompt.sections.filter { sharedKeys.contains($0.key) }.map { "\($0.key): \($0.text)" }
        if !shared.isEmpty, let detailed = prompt.sections.first(where: { $0.key == "detailed_description" }) {
            let detail = action(detailed.text).joined(separator: "\n")
            let audio = prompt.sections.filter { ["overall_soundscape", "non_diegetic_music"].contains($0.key) }
                .map { "\($0.key): \($0.text)" }
            return ((["integrated_multimodal_description: " + detail] + audio).joined(separator: "\n\n"), shared)
        }
        let description = "integrated_multimodal_description:"
        if let label = prompt.text.range(
            of: description,
            options: .anchored,
            range: prompt.text.startIndex ..< prompt.text.endIndex
        )
            ?? prompt.text.range(of: "\n" + description) {
            let alignment = prompt.text[..<label.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
            let body = prompt.text[label.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
            return (([alignment] + action(body)).filter { !$0.isEmpty }.joined(separator: "\n"), [])
        }
        return (action(prompt.text).joined(separator: "\n"), [])
    }

    private func bind(
        _ inputs: [TakeInput],
        overrides: inout H3CockpitGraph.Overrides,
        branches: inout Set<H3CockpitGraph.Branch>
    ) throws {
        let pictureBranches: [H3CockpitGraph.Branch] = [.reference1, .reference2, .reference3, .reference4]
        var pictureLabels: [String] = []
        var weights: [JSONValue] = []
        for input in inputs {
            guard let socket = input.socket else { continue }
            let file = URL(fileURLWithPath: input.retainedPath).lastPathComponent
            switch input.role {
            case "adapter":
                weights.append(.object([
                    "active": .bool(true),
                    "name": .string(file),
                    "strength": .double(input.strength ?? 1),
                ]))
            case "refpack":
                overrides[socket] = .string("refpack: " + file)
            case "refmod":
                overrides[socket] = .string("refmod: " + file)
                overrides[.init(node: "192", input: "refmod_strength")] = .double(input.strength ?? 1)
            case "reference":
                guard pictureLabels.count < pictureBranches.count
                else { throw StudioError.message("Use at most four pictures.") }
                branches.insert(pictureBranches[pictureLabels.count])
                pictureLabels.append("<Picture \(pictureLabels.count + 1)> depicts \(input.slot).")
                overrides[socket] = .string(file)
            default:
                overrides[socket] = .string(file)
            }
        }
        if !weights.isEmpty { overrides[CockpitLoRAValues.rows] = .array(weights) }
        if !pictureLabels.isEmpty {
            let address = H3CockpitFieldAddress(node: "35", input: "reference_sections")
            overrides[address] = .string(([overrides[address]?.stringValue].compactMap(\.self) + pictureLabels)
                .joined(separator: "\n"))
        }
    }
}
