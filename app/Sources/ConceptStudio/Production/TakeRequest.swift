import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

struct TakeBeat: Codable, Equatable {
    let text: String
    let frameCount: Int
}

struct TakeRequest: Codable {
    enum SeedPolicy: String, Codable { case fixed, independentRandom }

    let recipeID: ShotRecipe
    var seed: Int
    let expectedFrameCount: Int
    var graph: JSONObject
    var solar: SolarShot?
    var renderModel: ShotRenderModel?
    var ltxSingleStageDraft: Bool?
    var branches: Set<H3CockpitGraph.Branch> = [.manualPrompts]
    var routes: [ShotRoute] = []
    var guideFrames: [Int] = []
    var beats: [TakeBeat] = []
    var refPackWindows: [TakeRefPackWindow]?
    var promptRewriteFailed: Bool?
    /// What the prompt writer could not be told about the film, in sentences for a person.
    var promptLeftOut: [String]?
    var reviewedPrompt = ""
    var labels: [String: String] = [:]
    var requestedSeconds: Double?
    var batchCount = 1
    var seedPolicy = SeedPolicy.fixed
    var automaticVRAMProfile = true
    var stage = H3CockpitGraph.Stage.generateOnly
    var fps = FrameGrid.fps
    var submittedPath: String?
    var submittedDigest: String?

    /// Guide marks include both ends of the timeline even when neither end supplied a picture.
    var blockoutMarks: [Int] {
        guideFrames.filter { $0 > 0 && $0 < expectedFrameCount - 1 }
    }

    var stillGuideFrames: [Int] {
        ShotFrameEndpoint.allCases.compactMap { endpoint in
            guard branches.contains(endpoint.branch) else { return nil }
            return endpoint == .first ? 0 : expectedFrameCount - 1
        }
    }

    /// Either recipe at exactly 15 s requires the complete movie under automatic selection.
    var requiresContinuousMovie: Bool {
        renderModel == .ltx25 || recipeID == .longTake ||
            requestedSeconds == ShotRecipe.clipLimit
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
    /// Timing, transport and route fields have exactly one owner, even after opening an edited plan.
    var generationOverrides: H3CockpitGraph.Overrides {
        let allowed = Set(Self.advancedFields.compactMap(\.address) + [Self.megapixels, Self.steps, Self.sampler])
        return overrides.filter { allowed.contains($0.key) }
    }

    func request(
        for shot: Shot,
        id: UUID,
        seed: Int,
        inputs: [TakeInput],
        graph: H3CockpitGraph,
        wardrobe: [ShotWardrobe] = [],
        written: ShotPromptWriter.Written? = nil,
        referenceMap: ShotReferenceMap? = nil,
        windowTiming: ShotWindowTiming? = nil,
        refPackWindows: [TakeRefPackWindow]? = nil
    ) throws -> TakeRequest {
        let prompt = try renderPrompt(for: shot)
        let reviewed = prompt.text
        let recipe = recipe(for: shot)
        let lengths = try (windowTiming ?? promptTiming(for: shot)).beatFrames
        let compiled = manualPrompt(prompt, wardrobe: wardrobe)
        guard recipe == .clip || written?.prompts.count == lengths.count else {
            throw StudioError.message(ShotPromptWriter.longTakeFailure)
        }
        let texts = written?.prompts ?? [compiled.beat]
        let beats = zip(texts, lengths).map { TakeBeat(text: $0, frameCount: $1) }
        var effective = generationOverrides
        var active = renderBranches.intersection(Self.allowedBranches)
        active.insert(.manualPrompts)
        effective[.init(node: "15", input: "run_name")] = .string(id.uuidString)
        effective[.init(node: "15", input: "next_free")] = .bool(false)
        effective[.init(node: "71", input: "if_exists")] = .string("error")
        effective[.init(node: "27", input: "continuity")] = .string("one take")
        applyWindowSettings(recipe: recipe, frames: shot.frameCount, graph: graph, overrides: &effective)
        let boxes = beats.enumerated().map { index, beat in
            var box: JSONObject = [
                "text": .string(beat.text),
                "seconds": .double(Double(beat.frameCount) / Double(FrameGrid.fps)),
                "seed_offset": .int(0),
            ]
            // A single beat uses the whole set. Only scoped beats need a selection on the wire.
            if lengths.count > 1, let refPackWindows {
                box["refpack_labels"] = .array(refPackWindows[index].beatLabels.map(JSONValue.string))
            }
            return JSONValue.object(box)
        }
        effective[.init(node: "35", input: "shots_json")] = .string(JSONValue.array(boxes).pythonDumps())
        let autoSections: [String]
        if let clipSections = try clipSections(prompt, written: written?.sections ?? [:], references: referenceMap) {
            autoSections = clipSections
        } else if let referenceMap, !referenceMap.isEmpty {
            let derived = ShotPromptCompiler.sharedReferenceSections(for: referenceMap)
            if let summary = compiled.shared.first(where: { $0.hasPrefix("summary:") }), derived.count == 3 {
                autoSections = [derived[0], summary, derived[2]]
            } else {
                autoSections = derived
            }
        } else {
            autoSections = compiled.shared
        }
        if !autoSections.isEmpty {
            effective[.init(node: "35", input: "reference_sections")] = .string(autoSections.joined(separator: "\n\n"))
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
        var request = try TakeRequest(
            recipeID: recipe,
            seed: seed,
            expectedFrameCount: shot.frameCount,
            graph: timedGuide?.connect(to: nodes) ?? nodes,
            branches: active,
            routes: routes,
            guideFrames: [0] + shot.guideFrames + [shot.frameCount - 1],
            beats: beats,
            refPackWindows: refPackWindows,
            reviewedPrompt: reviewed
        )
        request.requestedSeconds = duration(for: shot)
        request.promptLeftOut = written.flatMap { $0.leftOut.isEmpty ? nil : $0.leftOut }
        request.seedPolicy = fixedSeed == nil ? .independentRandom : .fixed
        request.automaticVRAMProfile = !self.controls.keys
            .contains { $0 == "50.profile" || $0.hasPrefix("50.profile.") }
        let controls = request.controls
        for field in Self.catalog?.fields ?? [] {
            if let key = field.address?.fieldID, controls[key] != nil { request.labels[key] = field.label }
        }
        return request
    }

    /// Resolved wardrobe sentences that the shot text does not already carry,
    /// followed by the text with each unassigned outfit sentence replaced by its assigned one.
    func withCast(_ text: String, prompt: ShotPrompt, wardrobe: [ShotWardrobe]) -> [String] {
        _ = prompt
        var additions: [String] = []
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

    private static let sharedKeys = ["subject_definitions", "summary", "retention_analysis"]

    /// The reference sections a shot that edits or continues a clip still needs from the prompt model.
    func unwrittenClipSections(_ prompt: ShotPrompt, references: ShotReferenceMap?) -> [String] {
        guard references?.groups.contains(where: \.isSourceClip) == true else { return [] }
        return Self.sharedKeys.filter { key in !prompt.sections.contains { $0.key == key && !$0.text.isBlank } }
    }

    /// The director's sections, completed by the prompt model's. The app has no wording of its own for these shots.
    private func clipSections(
        _ prompt: ShotPrompt, written: [String: String], references: ShotReferenceMap?
    ) throws -> [String]? {
        guard references?.groups.contains(where: \.isSourceClip) == true else { return nil }
        return try Self.sharedKeys.map { key in
            let own = prompt.sections.first { $0.key == key }?.text ?? ""
            guard let text = [own, written[key] ?? ""].first(where: { !$0.isBlank }) else {
                throw StudioError.message(ShotPromptWriter.clipFailure)
            }
            return "\(key): \(text)"
        }
    }

    private func manualPrompt(_ prompt: ShotPrompt, wardrobe: [ShotWardrobe]) -> (beat: String, shared: [String]) {
        func action(_ text: String) -> [String] {
            withCast(text, prompt: prompt, wardrobe: wardrobe)
        }
        let shared = prompt.sections.filter { Self.sharedKeys.contains($0.key) }.map { "\($0.key): \($0.text)" }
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

    /// The Ref2VA checkpoint a take loads whenever it carries a RefPack; every other take keeps
    /// the graph's FL2VA checkpoint. Both are in the h3-pod-kit's default pull.
    static let referenceCheckpoint = "Minimax-h3_Singularity_ref2va_v2_pruned_bf16_was_r2.safetensors"

    private func bind(
        _ inputs: [TakeInput],
        overrides: inout H3CockpitGraph.Overrides,
        branches: inout Set<H3CockpitGraph.Branch>
    ) throws {
        _ = branches
        var weights: [JSONValue] = []
        for input in inputs where input.role != "anchor" {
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
            default:
                overrides[socket] = .string(file)
            }
        }
        if inputs.contains(where: { $0.role == "refpack" }) {
            overrides[.init(node: "41", input: "unet_name")] = .string(Self.referenceCheckpoint)
        }
        if !weights.isEmpty { overrides[CockpitLoRAValues.rows] = .array(weights) }
    }
}

extension TakeRequest {
    /// The frozen reference sections by key.
    var referenceSections: [String: String] {
        let text = controls["35.reference_sections"]?.stringValue ?? ""
        let headings = text.matches(of: /(?m)^(subject_definitions|summary|retention_analysis):/)
        let ends = headings.dropFirst().map(\.range.lowerBound) + [text.endIndex]
        return Dictionary(zip(headings, ends).map { heading, end in
            (
                String(heading.output.1),
                text[heading.range.upperBound ..< end]
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            )
        }) { first, _ in first }
    }
}
