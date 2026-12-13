import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Native ComfyUI LTX-2.5 distilled recipes. Text and first-frame shots use the
/// two-stage spatial upscaler. First + last condition one full-size AV pass.
enum LTXClip {
    static let lastNeedsFirst = "LTX-2.5 needs a first frame when you supply a last frame."

    static func graph(
        id: UUID, prompt: String, seed: Int, frames: Int, canvas: ShotCanvas, inputs: [TakeInput]
    ) throws -> JSONObject {
        guard let file = Bundle.module.url(forResource: "ltx-clip", withExtension: "json", subdirectory: "Cockpit"),
              let nodes = try JSONValue(parsing: Data(contentsOf: file)).objectValue else {
            throw StudioError.message("The LTX-2.5 Clip workflow is missing from the app bundle.")
        }
        var draft = H3CockpitGraph.Draft(nodes)
        let first = inputs.contains { $0.role == H3CockpitGraph.Branch.startFrame.rawValue }
        let last = inputs.contains { $0.role == H3CockpitGraph.Branch.endFrame.rawValue }
        guard !last || first else { throw StudioError.message(lastNeedsFirst) }
        let divisor = last ? 1 : 2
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
}

extension ShotPlan {
    func ltxRequest(
        for shot: Shot,
        id: UUID,
        seed: Int,
        inputs: [TakeInput],
        assets: [ProductionAsset]
    ) throws -> TakeRequest {
        guard hasValidDuration(for: shot) else { throw StudioError.message(Self.durationError(for: shot)) }
        let text = try renderPrompt(for: shot)
        let passage = text.sections
            .filter { !["subject_definitions", "summary", "retention_analysis"].contains($0.key) }
        let scene = passage.isEmpty ? text.text : passage.map(\.text).joined(separator: " ")
        let cast = routes.compactMap { route -> String? in
            guard let asset = assets.first(where: { $0.slug == route.slug }) else { return nil }
            var detail = route.method == .textOnly ? "\(asset.name). \(asset.description)" : ""
            if let wearer = assets.first(where: { $0.slug == route.wornBy }) {
                detail += " \(wearer.name) wears \(asset.name)."
            }
            return detail
        }
        func value(_ input: String) -> String {
            overrides[.init(node: "35", input: input)]?.stringValue ?? ""
        }
        let parts = [value("style"), scene] + cast + [value("soundscape"), value("music")]
        let prompt = parts.map {
            $0.replacingOccurrences(
                of: #"(?m)^(integrated_multimodal_description|overall_soundscape|non_diegetic_music):\s*"#,
                with: "", options: .regularExpression
            ).trimmingCharacters(in: .whitespacesAndNewlines)
        }.filter { !$0.isEmpty }
            .map { ".!?".contains($0.last ?? ".") ? $0 : $0 + "." }.joined(separator: " ")
        guard !prompt.isEmpty else { throw StudioError.message(Self.emptyShotMessage) }
        guard prompt.range(
            of: #"<(Subject|Picture|Audio|Video)\s+\d+>"#,
            options: [.regularExpression, .caseInsensitive]
        ) == nil else {
            throw StudioError.message("Replace H3 reference tags with names in the LTX-2.5 Shot text.")
        }
        let graph = try LTXClip.graph(
            id: id, prompt: prompt, seed: seed, frames: shot.frameCount,
            canvas: ShotFrame(shot: shot, plan: self).resolution(), inputs: inputs
        )
        return TakeRequest(
            recipeID: .clip, seed: seed, expectedFrameCount: shot.frameCount, graph: graph, renderModel: .ltx25,
            branches: renderBranches.intersection([.startFrame, .endFrame]), routes: routes,
            beats: [.init(text: prompt, frameCount: shot.frameCount)], reviewedPrompt: prompt,
            requestedSeconds: duration(for: shot), automaticVRAMProfile: false, recipeVersion: 2
        )
    }
}
