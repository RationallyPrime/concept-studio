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
    /// MMH3LongTake gives every beat its own window on a single latent. Its window cap rounds
    /// down to an H3 grid point; window size rounds up to a multiple of five video latents.
    func beatFrames(for shot: Shot, graph: H3CockpitGraph) throws -> [Int] {
        guard recipeID.accepts(seconds: duration(for: shot)), FrameGrid.isValid(shot.frameCount),
              shot.frameCount <= Self.frameCount(seconds: 60) else {
            throw StudioError.message("Use Clip up to 15 s or Long take from 15 to 60 s.")
        }
        let capAddress = H3CockpitFieldAddress(node: "27", input: "continuity.max_window_seconds")
        let overlapAddress = H3CockpitFieldAddress(node: "27", input: "continuity.overlap_seconds")
        guard let cap = graph.value(at: capAddress, overrides: overrides)?.doubleValue,
              let overlap = graph.value(at: overlapAddress, overrides: overrides)?.doubleValue,
              cap.isFinite, overlap.isFinite, cap >= 1, cap <= 150, (0 ... cap).contains(overlap) else {
            throw StudioError.message("Set a valid generation window and overlap in Advanced.")
        }
        let latents = (shot.frameCount - 5) / 17 * 5 + 2
        let capLatents = (Int((cap * 24).rounded(.down)) - 5) / 17 * 5 + 2
        let overlapLatents = max(1, Int((overlap * 24 * 5 / 17).rounded(.toNearestOrEven)))
        if latents <= capLatents { return [shot.frameCount] }
        guard recipeID == .longTake, capLatents > overlapLatents + 2 else {
            throw StudioError.message("Increase the generation window or reduce its overlap in Advanced.")
        }
        for count in 2 ... min(shot.frameCount, H3CockpitGraph.manualShotCountRange.upperBound) {
            let required = latents + (count - 1) * overlapLatents
            let roundedWindow = (required + count * 5 - 1) / (count * 5) * 5
            if roundedWindow <= capLatents, roundedWindow - overlapLatents >= 3 {
                let beats = (0 ..< count).map { (shot.frameCount * ($0 + 1)) / count - (shot.frameCount * $0) / count }
                guard Self.windowsCoverBeats(beats, latents: latents, window: roundedWindow, overlap: overlapLatents)
                else {
                    throw StudioError
                        .message("The windows do not each own one beat. Increase the window or reduce its overlap.")
                }
                return beats
            }
        }
        throw StudioError.message("These windows cannot cover this take. Increase their maximum length.")
    }

    func request(
        for shot: Shot,
        id: UUID,
        seed: Int,
        inputs: [TakeInput],
        graph: H3CockpitGraph
    ) throws -> TakeRequest {
        guard let prompt = shot.prompt, !prompt.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("Write and review a prompt in the blocking editor.")
        }
        let reviewed = prompt.text
        let lengths = try beatFrames(for: shot, graph: graph)
        let compiled = manualPrompt(prompt)
        let beats = lengths.map { TakeBeat(text: compiled.beat, frameCount: $0) }
        var effective = overrides
        var active = branches.intersection(Self.allowedBranches)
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
        try applyCanvas(shot.canvas, to: &effective)
        try bind(inputs, overrides: &effective, branches: &active)
        let form = H3CockpitGraph.Inputs(
            scene: reviewed,
            seconds: Double(lengths[0]) / Double(FrameGrid.fps),
            shotCount: lengths.count,
            seed: seed
        )
        let nodes = try graph.prompt(for: form, stage: .generateOnly, branches: active, overrides: effective)
        var request = TakeRequest(
            recipeID: recipeID,
            seed: seed,
            expectedFrameCount: shot.frameCount,
            graph: nodes,
            branches: active,
            routes: routes,
            guideFrames: [0] + shot.guideFrames + [shot.frameCount - 1],
            beats: beats,
            reviewedPrompt: reviewed
        )
        request.requestedSeconds = duration(for: shot)
        request.batchCount = takeCount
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
    private func manualPrompt(_ prompt: ShotPrompt) -> (beat: String, shared: [String]) {
        let words = routes.filter { $0.method == .text && !prompt.text.contains($0.description) }.map(\.description)
        let sharedKeys = ["subject_definitions", "summary", "retention_analysis"]
        let shared = prompt.sections.filter { sharedKeys.contains($0.key) }.map { "\($0.key): \($0.text)" }
        if !shared.isEmpty, let detailed = prompt.sections.first(where: { $0.key == "detailed_description" }) {
            let action = (words + [detailed.text]).joined(separator: "\n")
            let audio = prompt.sections.filter { ["overall_soundscape", "non_diegetic_music"].contains($0.key) }
                .map { "\($0.key): \($0.text)" }
            return ((["integrated_multimodal_description: " + action] + audio).joined(separator: "\n\n"), shared)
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
            return (([alignment] + words + [body]).filter { !$0.isEmpty }.joined(separator: "\n"), [])
        }
        return ((words + [prompt.text]).joined(separator: "\n"), [])
    }

    private func applyCanvas(_ canvas: ShotCanvas, to effective: inout H3CockpitGraph.Overrides) throws {
        let ratios: [(String, Double)] = [
            ("1:1", 1), ("16:9", 16.0 / 9), ("9:16", 9.0 / 16), ("4:3", 4.0 / 3), ("3:4", 3.0 / 4), ("21:9", 21.0 / 9),
        ]
        guard canvas.isValid else { throw StudioError.message("Choose a valid shot canvas.") }
        if let shape = ratios.first(where: { abs($0.1 - canvas.aspect) < 1e-9 }) {
            effective[.init(node: "18", input: "aspect_ratio")] = .string(shape.0)
        } else {
            // Preserve a custom plan's shape on H3's 32-pixel canvas grid at its chosen resolution.
            let mp = effective[Self.megapixels]?.doubleValue ?? 0.5
            guard mp.isFinite,
                  (0.0625 ... 16).contains(mp) else { throw StudioError.message("Choose a valid resolution.") }
            let height = sqrt(mp * 1_000_000 / canvas.aspect)
            let width = height * canvas.aspect
            let dimensions = [width, height].map { Int(($0 / 32).rounded()) * 32 }
            guard dimensions.allSatisfy({ (256 ... 4096).contains($0) }) else {
                throw StudioError.message("This canvas and resolution exceed the H3 custom size range.")
            }
            effective[.init(node: "18", input: "aspect_ratio")] = .string("custom")
            effective[.init(node: "18", input: "aspect_ratio.width")] = .int(dimensions[0])
            effective[.init(node: "18", input: "aspect_ratio.height")] = .int(dimensions[1])
            effective.removeValue(forKey: Self.megapixels)
        }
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
