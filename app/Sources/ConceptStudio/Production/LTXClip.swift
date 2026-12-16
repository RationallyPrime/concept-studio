import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Native ComfyUI LTX-2.5 distilled recipes. Text and first-frame shots use the
/// two-stage spatial upscaler. First + last condition one full-size AV pass.
enum LTXClip {
    static let draftHasNoLast = "An LTX draft cannot use a last frame. Remove it in Staging or turn off Draft in Setup."
    static let lastNeedsFirst = "LTX-2.5 needs a first frame when you supply a last frame."

    static func template() throws -> JSONObject {
        guard let file = Bundle.module.url(forResource: "ltx-clip", withExtension: "json", subdirectory: "Cockpit"),
              let nodes = try JSONValue(parsing: Data(contentsOf: file)).objectValue else {
            throw StudioError.message("The LTX-2.5 Clip workflow is missing from the app bundle.")
        }
        return nodes
    }

    static func graph(
        id: UUID, prompt: String, seed: Int, frames: Int, canvas: ShotCanvas, inputs: [TakeInput],
        draft singleStage: Bool = false
    ) throws -> JSONObject {
        let nodes = try template()
        var draft = H3CockpitGraph.Draft(nodes)
        let first = inputs.contains { $0.role == H3CockpitGraph.Branch.startFrame.rawValue }
        let last = inputs.contains { $0.role == H3CockpitGraph.Branch.endFrame.rawValue }
        guard !last || first else { throw StudioError.message(lastNeedsFirst) }
        guard !(singleStage && last) else {
            throw StudioError.message(draftHasNoLast)
        }
        let divisor = (last || singleStage) ? 1 : 2
        guard ShotRenderModel.ltx25.isValid(frames), frames <= ShotRenderModel.ltx25.maxFrames,
              [canvas.width, canvas.height].allSatisfy({ $0 > 0 && $0.isMultiple(of: 32 * divisor) }) else {
            throw StudioError.message("Choose a valid size and duration for the LTX-2.5 Clip.")
        }
        draft.set("video", "width", .int(canvas.width / divisor))
        draft.set("video", "height", .int(canvas.height / divisor))
        draft.set("video", "length", .int(frames))
        draft.set("audio", "frames_number", .int(frames))
        draft.set("prompt", "text", .string(prompt))
        draft.set("noise", "noise_seed", .int(seed))
        draft.set("71", "filename_prefix", .string("ConceptStudio/" + id.uuidString))
        if last {
            for node in ["resizeFirst", "resizeLast"] {
                draft.set(node, "resize_type.width", .int(canvas.width))
                draft.set(node, "resize_type.height", .int(canvas.height))
            }
            draft.connect("guider", "positive", from: "lastGuide")
            draft.connect("guider", "negative", from: "lastGuide", output: 1)
            draft.connect("av", "video_latent", from: "lastGuide", output: 2)
            draft.connect("sample", "sampler", from: "keySampler")
            draft.connect("split", "av_latent", from: "sample", output: 1)
            draft.connect("decodeVideo", "samples", from: "crop", output: 2)
            draft.connect("decodeAudio", "samples", from: "split", output: 1)
        } else if singleStage {
            if first {
                draft.connect("av", "video_latent", from: "firstInPlace")
            }
            draft.connect("decodeVideo", "samples", from: "split", output: 0)
            draft.connect("decodeAudio", "samples", from: "split", output: 1)
        } else if first {
            draft.connect("av", "video_latent", from: "firstInPlace")
            draft.connect("refineAV", "video_latent", from: "refineInPlace")
        }
        var model = "model"
        for input in inputs {
            guard let socket = input.socket else { continue }
            let file = (input.retainedPath as NSString).lastPathComponent
            if input.role == "adapter" {
                draft.nodes[socket.node] = .object([
                    "class_type": .string("LoraLoaderModelOnly"),
                    "inputs": .object([
                        "model": .array([.string(model), .int(0)]),
                        "lora_name": .string(file), "strength_model": .double(input.strength ?? 1),
                    ]),
                ])
                model = socket.node
            } else {
                guard socket.input == "image", draft.value(socket) != nil else {
                    throw StudioError.message("Remove the H3-only input \(input.slot) from this LTX-2.5 shot.")
                }
                draft.set(socket, .string(file))
            }
        }
        draft.connect("guider", "model", from: model)
        return try draft.reachable(from: ["71"])
    }

    /// Shared IC-LoRA video guide wiring used by LTX Pixel Spatial Upscaler 2× (`L17`) and
    /// LTX Ingredients (`L04`). Attaches `LTXICLoRALoaderModelOnly`, `LTXAddVideoICLoRAGuide`,
    /// `CFGGuider`, and `LTXVCropGuides` onto `LTXClip.template()`.
    static func attachICLoRAGuide(
        to draft: inout H3CockpitGraph.Draft,
        adapterFile: String,
        strength: Double,
        imageSourceNode: String,
        latentDownscaleFactor: Double
    ) {
        draft.nodes["ic"] = .object([
            "class_type": .string("LTXICLoRALoaderModelOnly"),
            "inputs": .object([
                "model": .array([.string("model"), .int(0)]),
                "lora_name": .string(adapterFile),
                "strength_model": .double(strength),
            ]),
        ])
        draft.nodes["baseReference"] = .object([
            "class_type": .string("LTXAddVideoICLoRAGuide"),
            "inputs": .object([
                "positive": .array([.string("conditioning"), .int(0)]),
                "negative": .array([.string("conditioning"), .int(1)]),
                "latent": .array([.string("video"), .int(0)]),
                "vae": .array([.string("videoVAE"), .int(0)]),
                "image": .array([.string(imageSourceNode), .int(0)]),
                "frame_idx": .int(0),
                "strength": .double(strength),
                "latent_downscale_factor": .double(latentDownscaleFactor),
                "crop": .string("disabled"),
                "use_tiled_encode": .bool(false),
                "tile_size": .int(256),
                "tile_overlap": .int(64),
                "use_streaming": .bool(false),
                "tile_frames": .int(97),
            ]),
        ])
        draft.nodes["baseCFG"] = .object([
            "class_type": .string("CFGGuider"),
            "inputs": .object([
                "model": .array([.string("ic"), .int(0)]),
                "positive": .array([.string("baseReference"), .int(0)]),
                "negative": .array([.string("baseReference"), .int(1)]),
                "cfg": .double(1.0),
            ]),
        ])
        draft.nodes["baseTrim"] = .object([
            "class_type": .string("LTXVCropGuides"),
            "inputs": .object([
                "positive": .array([.string("baseReference"), .int(0)]),
                "negative": .array([.string("baseReference"), .int(1)]),
                "latent": .array([.string("split"), .int(0)]),
            ]),
        ])
        draft.connect("av", "video_latent", from: "baseReference", output: 2)
        draft.connect("sample", "guider", from: "baseCFG")
        draft.connect("decodeVideo", "samples", from: "baseTrim", output: 2)
    }
}

extension ShotPlan {
    var ltxKeyframeMode: PromptFacts.KeyframeMode {
        let first = source(for: .first) != .none
        let last = source(for: .last) != .none
        if first, last { return .firstAndLast }
        if first { return .first }
        return .none
    }

    func ltxRequest(
        for shot: Shot,
        id: UUID,
        seed: Int,
        inputs: [TakeInput]
    ) throws -> TakeRequest {
        guard hasValidDuration(for: shot) else { throw StudioError.message(Self.durationError(for: shot)) }
        let reviewed = try renderPrompt(for: shot).text
        let problems = ShotPromptCompiler.ltxProblems(in: reviewed)
        guard problems.isEmpty else {
            throw StudioError.message(problems.joined(separator: "\n"))
        }
        let singleStage = ltxDraftOnly == true
        guard !(singleStage && source(for: .last) != .none) else {
            throw StudioError.message(LTXClip.draftHasNoLast)
        }
        let graph = try LTXClip.graph(
            id: id, prompt: reviewed, seed: seed, frames: shot.frameCount,
            canvas: ShotFrame(shot: shot, plan: self).resolution(), inputs: inputs, draft: singleStage
        )
        var request = TakeRequest(
            recipeID: .clip, seed: seed, expectedFrameCount: shot.frameCount, graph: graph, renderModel: .ltx25,
            branches: renderBranches.intersection([.startFrame, .endFrame]), routes: routes,
            beats: [.init(text: reviewed, frameCount: shot.frameCount)], reviewedPrompt: reviewed,
            requestedSeconds: duration(for: shot), automaticVRAMProfile: false
        )
        if singleStage { request.ltxSingleStageDraft = true }
        return request
    }
}

extension ProductionProject {
    /// Looks up non-empty trigger words for adapters actively routed in `plan`, deduplicating shared adapter IDs.
    @MainActor
    func adapterTriggers(
        for plan: ShotPlan,
        library: AdapterLibrary
    ) -> [UUID: [String]] {
        let adapterSlugs = Set(
            plan.routes
                .filter { $0.method == .adapter && $0.importedAdapterID == nil }
                .map(\.slug)
        )
        var triggers: [UUID: [String]] = [:]
        for asset in assets where adapterSlugs.contains(asset.slug) {
            guard let id = asset.adapterID, triggers[id] == nil,
                  let words = try? library.triggers(for: id), !words.isEmpty else { continue }
            triggers[id] = words
        }
        return triggers
    }

    /// Structured scene, cast-relationship, keyframe, camera, timing, and dialogue facts for LTX-2.5 prompt writing.
    func ltxPromptFacts(
        scene: PrevisScene,
        shot: Shot,
        plan: ShotPlan,
        catalog: ContentCatalog,
        adapterTriggers: [UUID: [String]] = [:]
    ) throws -> PromptFacts {
        var seenSlugs: Set<String> = []
        var cast: [PromptFacts.CastReference] = []
        for route in plan.routes where seenSlugs.insert(route.slug).inserted {
            guard let asset = assets.first(where: { $0.slug == route.slug }) else { continue }
            let entityIDs = scene.entities
                .filter { $0.referenceAssetSlug == route.slug }
                .map(\.id)
            let wornBy = route.wornBy.map { wearerSlug in
                assets.first(where: { $0.slug == wearerSlug })?.name ?? wearerSlug
            }
            let trigger: String?
            if route.method == .adapter {
                if let importedID = route.importedAdapterID {
                    let raw = asset.hubAdapters
                        .first(where: { $0.id == importedID && $0.isCompatible(with: .ltx25) })?.trigger
                        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                    trigger = raw.isEmpty ? nil : raw
                } else if let adapterID = asset.adapterID {
                    let joined = (adapterTriggers[adapterID] ?? [])
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                        .joined(separator: ", ")
                    trigger = joined.isEmpty ? nil : joined
                } else {
                    trigger = nil
                }
            } else {
                trigger = nil
            }
            cast.append(PromptFacts.CastReference(
                slug: asset.slug,
                name: asset.name,
                role: asset.role,
                description: asset.description,
                entityIDs: entityIDs,
                wornBy: wornBy,
                trigger: trigger
            ))
        }
        let boundSlugs = scene.entities.compactMap(\.referenceAssetSlug) + shot.referenceAssetSlugs
        for slug in boundSlugs where seenSlugs.insert(slug).inserted {
            guard let asset = assets.first(where: { $0.slug == slug }) else { continue }
            let entityIDs = scene.entities
                .filter { $0.referenceAssetSlug == slug }
                .map(\.id)
            cast.append(PromptFacts.CastReference(
                slug: asset.slug,
                name: asset.name,
                role: asset.role,
                description: asset.description,
                entityIDs: entityIDs
            ))
        }
        let style = plan.controls[ShotPlan.style.fieldID]?.stringValue
        let sound = plan.controls[H3CockpitFieldAddress(node: "35", input: "soundscape").fieldID]?.stringValue
        let music = plan.controls[H3CockpitFieldAddress(node: "35", input: "music").fieldID]?.stringValue
        return try ShotPromptCompiler.facts(
            scene: scene,
            shotID: shot.id,
            catalog: catalog,
            referenceMap: nil,
            cast: cast,
            keys: plan.ltxKeyframeMode,
            style: style,
            sound: sound,
            music: music
        )
    }
}
