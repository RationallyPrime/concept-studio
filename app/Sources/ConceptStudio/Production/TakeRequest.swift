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
        let recipe = recipe(for: shot)
        let lengths = try beatFrames(for: shot)
        let compiled = recipe == .clip ? manualPrompt(prompt, wardrobe: wardrobe) : (beat: "", shared: [])
        let beats = recipe == .clip ? [TakeBeat(text: compiled.beat, frameCount: shot.frameCount)] : []
        var effective = overrides
        var active = renderBranches.intersection(Self.allowedBranches)
        if recipe == .clip { active.insert(.manualPrompts) }
        // Timing, transport and route fields have exactly one owner, even after opening an edited plan.
        let allowed = Set(Self.advancedFields.compactMap(\.address) + [Self.megapixels, Self.steps, Self.sampler])
        effective = effective.filter { allowed.contains($0.key) }
        effective[.init(node: "15", input: "run_name")] = .string(id.uuidString)
        effective[.init(node: "15", input: "next_free")] = .bool(false)
        effective[.init(node: "71", input: "if_exists")] = .string("error")
        effective[.init(node: "27", input: "continuity")] = .string("one take")
        applyWindowSettings(recipe: recipe, frames: shot.frameCount, graph: graph, overrides: &effective)
        let boxes = lengths.map { frames in
            JSONValue.object([
                "text": .string(compiled.beat),
                "seconds": .double(Double(frames) / Double(FrameGrid.fps)),
                "seed_offset": .int(0),
            ])
        }
        effective[.init(node: "35", input: "shots_json")] = .string(JSONValue.array(boxes).pythonDumps())
        if !compiled.shared.isEmpty, !inputs.contains(where: { $0.role == "refpack" }) {
            let address = H3CockpitFieldAddress(node: "35", input: "reference_sections")
            effective[address] = .string(([effective[address]?.stringValue].compactMap(\.self) + compiled.shared)
                .joined(separator: "\n\n"))
        }
        try applyCanvas(shot, to: &effective)
        try bind(inputs, overrides: &effective, branches: &active)
        let form = H3CockpitGraph.Inputs(
            // The writer gets the cast descriptions and wardrobe a clip's manual prompt would carry.
            scene: recipe == .clip ? reviewed : withCast(reviewed, prompt: prompt, wardrobe: wardrobe)
                .joined(separator: "\n"),
            seconds: Double(lengths[0]) / Double(FrameGrid.fps),
            shotCount: lengths.count,
            seed: seed
        )
        var nodes = try graph.prompt(for: form, stage: .generateOnly, branches: active, overrides: effective)
        if recipe == .longTake {
            nodes = Self.writerBeats(in: nodes, count: lengths.count, pictures: active.contains(.reference1))
        }
        var request = TakeRequest(
            recipeID: recipe,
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

    private static func writerBeats(in nodes: JSONObject, count: Int, pictures: Bool) -> JSONObject {
        var draft = H3CockpitGraph.Draft(nodes)
        // The writer's draft replaces shared audio. Link just its action beats to the composer
        // whose timing, style, soundscape, music and negative guidance the plan already owns.
        draft.set("162", "any_01", nil)
        draft.set("163", "any_01", nil)
        draft.nodes["236"] = nil
        for index in 0 ..< count {
            draft.connect("35", "text_\(index + 1)", from: "127", output: index)
        }

        if pictures {
            // Read the captioned pictures through MMH3References so the writer uses Ref2VA.
            draft.removeInputs(on: "127", prefix: "reference_")
            let referenceOutput = H3CockpitGraph.shotCountRange.upperBound + 3
            if let saved = draft.input("35", "reference_sections")?.stringValue, !saved.isEmpty {
                draft.connect("171", "string_a", from: "127", output: referenceOutput)
                draft.set("171", "string_b", .string(saved))
                draft.set("171", "delimiter", .string("\n\n"))
                draft.connect("35", "reference_sections", from: "171")
            } else {
                draft.connect("35", "reference_sections", from: "127", output: referenceOutput)
                draft.nodes["171"] = nil
            }
        } else {
            draft.nodes["171"] = nil
        }
        return draft.nodes
    }

    /// MMH3ShotPrompts takes the shared Ref2VA definitions once and each beat's description,
    /// sound and score separately. Keep the complete reviewed text alongside these graph inputs.
    /// Text-only cast descriptions and resolved wardrobe sentences that the shot text does not already carry,
    /// followed by the text with each unassigned outfit sentence replaced by its assigned one.
    private func withCast(_ text: String, prompt: ShotPrompt, wardrobe: [ShotWardrobe]) -> [String] {
        let worn = Set(wardrobe.map(\.outfitSlug))
        var additions = routes.filter {
            $0.method == .text && !worn.contains($0.slug) && !prompt.text.contains($0.description)
        }.map(\.description)
        var body = text
        for outfit in wardrobe {
            if let original = outfit.unassignedSentence, body.contains(original) {
                body = body.replacingOccurrences(of: original, with: outfit.sentence)
            } else if !body.contains(outfit.sentence) {
                additions.append(outfit.sentence)
            }
        }
        return additions + [body]
    }

    private func manualPrompt(_ prompt: ShotPrompt, wardrobe: [ShotWardrobe]) -> (beat: String, shared: [String]) {
        func action(_ text: String) -> [String] {
            withCast(text, prompt: prompt, wardrobe: wardrobe)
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
                pictureLabels.append(input.slot)
                overrides[socket] = .string(file)
            default:
                overrides[socket] = .string(file)
            }
        }
        if !weights.isEmpty { overrides[CockpitLoRAValues.rows] = .array(weights) }
        if !pictureLabels.isEmpty {
            let manual = branches.contains(.manualPrompts)
            let address = manual ? H3CockpitFieldAddress(node: "35", input: "reference_sections")
                : H3CockpitFieldAddress(node: "192", input: "labels")
            let labels = pictureLabels.enumerated().map { index, label in
                manual ? "<Picture \(index + 1)> depicts \(label)." : "Picture \(index + 1): \(label)"
            }
            overrides[address] = .string(([overrides[address]?.stringValue].compactMap(\.self) + labels)
                .joined(separator: "\n"))
        }
    }
}
