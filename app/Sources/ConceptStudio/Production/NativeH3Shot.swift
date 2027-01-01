import ConceptCore
import Foundation
import PrevisCore

/// A reviewed single-beat workload, with or without RefPacks. Only this route changes the stock model pins.
struct NativeH3Shot: Equatable {
    static let checkpoint = "Minimax-h3_Singularity_ref2va_v2_pruned_int8_convrot_r2.safetensors"
    static let locations = ["EUR-IS-2", "EUR-IS-1", "EUR-NO-1"]

    let canvas: ShotCanvas
    let frames: Int
    let pictures: Int
    let referenceTokens: Int
    let visionRows: Int
    let speed: Speed

    enum Speed: String {
        case full = "Full 30-step", pika = "Pika Flex 6-step", custom = "Custom"

        var title: String {
            switch self {
            case .full: "30 steps"
            case .pika: rawValue
            case .custom: "Custom · 16 steps"
            }
        }

        var sampling: String {
            self == .pika ? "LCM / Simple" : "ER SDE / SGM Uniform"
        }

        /// Read every adapter, shift and sigma value from the same Cockpit preset as the worker.
        private var fields: JSONObject? {
            guard var settings = try? ShotPlan.graph().choiceDefaults(
                at: .init(node: "49", input: "preset"), choice: rawValue
            ) else { return nil }
            if self == .custom { settings["steps"] = .int(16) }
            if self != .pika {
                settings["sampler"] = .string("er_sde")
                settings["scheduler"] = .string("sgm_uniform")
            }
            return settings
        }

        init?(plan: ShotPlan) {
            guard let selected = Self(rawValue: plan.controls["49.preset"]?.stringValue ?? Self.full.rawValue),
                  let recipe = selected.fields else { return nil }
            if selected == .custom {
                for key in ["steps", "sampler", "scheduler"] where plan.controls["49.preset." + key] != recipe[key] {
                    return nil
                }
            }
            for (key, value) in plan.controls where key.hasPrefix("49.preset.") {
                if selected == .full, key == ShotPlan.refineDenoise.fieldID { continue }
                guard recipe[String(key.dropFirst("49.preset.".count))] == value else { return nil }
            }
            self = selected
        }

        /// The stock 30-step preset retains its existing refinement fields. A speed recipe must
        /// exactly match the screen-tested generation and refinement values in the frozen graph.
        func matches(_ graph: H3CockpitGraph.Draft) -> Bool {
            guard graph.input("49", "preset") == .string(rawValue), let recipe = fields else { return false }
            return recipe.pairs.allSatisfy { key, value in
                if self == .full, key.hasPrefix("refine_") { return true }
                return graph.input("49", "preset." + key) == value
            }
        }

        static func validateNativeSubmission(_ nodes: JSONObject) throws {
            let graph = H3CockpitGraph.Draft(nodes)
            guard let name = graph.input("49", "preset")?.stringValue, let speed = Self(rawValue: name),
                  speed.matches(graph),
                  let width = graph.input("18", "aspect_ratio.width")?.intValue,
                  let height = graph.input("18", "aspect_ratio.height")?.intValue,
                  let frames = graph.input("71", "frames_per_shot")?.intValue,
                  NativeH3Shot.fitsCanvas(.init(width: width, height: height), frames: frames, speed: speed) else {
                throw RunPodServerless.SubmissionRejected(detail: "Review the speed settings for the native worker.")
            }
        }
    }

    /// The measured Full 30-step takes above 0.7 MP. Memory follows the number of pixels, so at five seconds the
    /// 768 × 1344 run also covers every shape with no more of them. Ten seconds was measured at that exact size.
    private static func largeCanvas(_ canvas: ShotCanvas, frames: Int) -> (seconds: Int, groups: Int)? {
        let pixels = canvas.width * canvas.height
        guard pixels > standardPixels, pixels <= 768 * 1344 else { return nil }
        if frames == 124 { return (245, 1) }
        let exact = min(canvas.width, canvas.height) == 768 && max(canvas.width, canvas.height) == 1344
        return frames == 243 && exact ? (513, 8) : nil
    }

    private static let standardPixels = 640 * 1120

    private static func fitsCanvas(_ canvas: ShotCanvas, frames: Int, speed: Speed) -> Bool {
        guard canvas.isValid, (124 ... 362).contains(frames), FrameGrid.isValid(frames),
              speed == .full || frames == 124 else { return false }
        return canvas.width * canvas.height <= standardPixels || largeCanvas(canvas, frames: frames) != nil
    }

    /// Custom 16 was only timed at 0.7 MP.
    var isLargerThanTimed: Bool {
        speed == .custom && canvas.width * canvas.height > Self.standardPixels
    }

    var attentionGroups: Int {
        if let measured = Self.largeCanvas(canvas, frames: frames) { return measured.groups }
        return frames > 243 && referenceTokens > 0 ? 8 : 1
    }

    /// Use exact higher-grid measurements, otherwise the next measured 0.7 MP row. Excludes queue time.
    var referenceSeconds: Int {
        if speed == .pika { return Self.largeCanvas(canvas, frames: frames) == nil ? 77 : 91 }
        if speed == .custom { return 115 }
        if let measured = Self.largeCanvas(canvas, frames: frames) { return measured.seconds }
        let column = max((max(referenceTokens, visionRows) + 1399) / 1400, (pictures + 1) / 2)
        if frames <= 124 { return [126, 148, 171, 182][column] }
        if frames <= 243 { return [240, 274, 303, 338][column] }
        return [392, 449, 489, 525][column]
    }

    init?(canvas: ShotCanvas, frames: Int, pictures: Int, referenceTokens: Int, visionRows: Int, speed: Speed = .full) {
        guard Self.fitsCanvas(canvas, frames: frames, speed: speed),
              (0 ... 6).contains(pictures), (0 ... 4200).contains(referenceTokens),
              (0 ... 4200).contains(visionRows),
              (pictures == 0) == (referenceTokens == 0), (pictures == 0) == (visionRows == 0),
              FrameGrid.videoLatents(for: frames) * (canvas.width / 32) * (canvas.height / 32) >= 12288
        else { return nil }
        self.canvas = canvas
        self.frames = frames
        self.pictures = pictures
        self.referenceTokens = referenceTokens
        self.visionRows = visionRows
        self.speed = speed
    }

    init?(shot: Shot, plan: ShotPlan, project: ProductionProject) {
        guard shot.model == .h3, plan.serverlessQuality != .maximum,
              plan.recipe(for: shot) == .clip, plan.timedGuide == nil,
              plan.routes.allSatisfy({ $0.method != .adapter }),
              plan.renderBranches.isSubset(of: [.manualPrompts, .sparseAttention, .feta, .nag, .generationPreview]),
              plan.renderBranches.contains(.sparseAttention), let speed = Speed(plan: plan),
              let resolution = try? ShotFrame(shot: shot, plan: plan).resolution() else { return nil }

        // An explicit sampler, checkpoint, guidance or memory override belongs to the director.
        for address in plan.generationOverrides.keys {
            switch (address.node, address.input) {
            case ("41", _), ("50", _), ("71", _), ("300", _), ("27", "frozen_steps"): return nil
            default: continue
            }
        }

        // Bound unmeasured prompts before and after the optional writer. UTF-8 bytes
        // conservatively bound the text pieces in the absence of a local Qwen tokenizer.
        var textBytes = plan.shotText(for: shot).utf8.count + plan.sharedPromptFields.reduce(0) { $0 + $1.utf8.count }
        var pictures = 0, tokens = 0, vision = 0
        let count = plan.routes.count(where: { $0.method == .refpack })
        if count > 0 {
            guard let selection = try? project.resolvedRefPackSelection(for: plan.routes),
                  selection.records.count == count,
                  let map = try? ReferenceAssetSafetensors.previewSceneMap(
                      entries: selection.entries,
                      bundleName: "shot"
                  ),
                  !map.groups.isEmpty, map.groups.allSatisfy({ $0.tokens > 0 }),
                  let rows = map.imageVisionRows else { return nil }
            vision = rows
            textBytes += map.groups.reduce(0) { $0 + $1.description.utf8.count }
            pictures = map.groups.flatMap(\.entryKinds).count
            tokens = map.totalTokens
        }
        guard textBytes <= Self.textLimit else { return nil }
        self.init(
            canvas: resolution, frames: shot.frameCount, pictures: pictures, referenceTokens: tokens,
            visionRows: vision,
            speed: speed
        )
    }

    private static let textLimit = 4096

    /// Apply once, before the graph is saved and before any Hub transfer or queue submission.
    func prepare(_ take: inout TakeRecord) throws {
        let request = take.request
        let windows = request.refPackWindows ?? []
        let window = windows.first
        let controls = request.controls
        let sharedBytes = ["style", "music", "soundscape", "reference_sections"].reduce(0) { total, field in
            total + (controls["35." + field]?.stringValue?.utf8.count ?? 0)
        }
        guard try [.fl2va, .ref2va].contains(take.serverlessVariant),
              !take.isServerlessPost, request.recipeID == .clip, request.stage == .generateOnly,
              request.beats.count == 1, request.beats[0].frameCount == frames,
              request.beats[0].text.utf8.count + sharedBytes <= Self.textLimit,
              request.expectedFrameCount == frames, ShotFrame.resolution(for: request) == canvas,
              request.automaticVRAMProfile, request.batchCount == 1,
              take.inputs.filter({ $0.socket != nil }).allSatisfy({ $0.role == "refpack" }),
              windows.count == (pictures > 0 ? 1 : 0), window?.referenceTokens ?? 0 == referenceTokens,
              window?.labels.count ?? 0 == pictures,
              window?.labels.allSatisfy({ $0.hasPrefix("<Picture ") }) ?? true,
              controls["300.sparse_attention"] == .string("sol-attn")
        else { throw StudioError.message("This shot changed. Review the render quality and cost again.") }

        var graph = H3CockpitGraph.Draft(request.graph)
        graph.set("41", "unet_name", .string(Self.checkpoint))
        graph.set("41", "clip_name", .string(H3ImageGraph.encoder))
        graph.set("18", "aspect_ratio", .string("custom"))
        graph.set("18", "aspect_ratio.megapixels", nil)
        graph.set("18", "aspect_ratio.width", .int(canvas.width))
        graph.set("18", "aspect_ratio.height", .int(canvas.height))
        graph.set("71", "width", .int(canvas.width))
        graph.set("71", "height", .int(canvas.height))
        graph.set("71", "frames_per_shot", .int(frames))
        if speed == .full {
            graph.set("49", "preset.sampler", .string("er_sde"))
            graph.set("49", "preset.scheduler", .string("sgm_uniform"))
        }
        guard speed.matches(graph) else {
            throw StudioError.message("The speed settings changed. Review the worker and cost again.")
        }
        graph.set("50", "profile", .string("custom"))
        graph.set("50", "profile.feedforward_chunks", .int(8))
        graph.set("50", "profile.attention_head_chunks", .int(attentionGroups))
        take.request.graph = graph.nodes
    }
}
