import ConceptCore
import Foundation
import PrevisCore

/// A reviewed single-beat Ref2VA workload. Only this route changes the stock model pins.
struct NativeH3Shot: Equatable {
    static let checkpoint = "Minimax-h3_Singularity_ref2va_v2_pruned_int8_convrot_r2.safetensors"
    static let locations = ["EUR-IS-2", "EUR-IS-1", "EUR-NO-1"]

    let canvas: ShotCanvas
    let frames: Int
    let pictures: Int
    let referenceTokens: Int
    let visionRows: Int

    var attentionGroups: Int {
        frames > 243 && referenceTokens > 0 ? 8 : 1
    }

    /// Round up to the next measured 0.7 MP row from the RefPack sweep. Execution excludes queue time.
    var referenceSeconds: Int {
        let column = max((max(referenceTokens, visionRows) + 1399) / 1400, (pictures + 1) / 2)
        if frames <= 124 { return [126, 148, 171, 182][column] }
        if frames <= 243 { return [240, 274, 303, 343][column] }
        return [392, 449, 489, 534][column]
    }

    init?(canvas: ShotCanvas, frames: Int, pictures: Int, referenceTokens: Int, visionRows: Int) {
        guard canvas.isValid, canvas.width * canvas.height <= 640 * 1120,
              (124 ... 362).contains(frames), FrameGrid.isValid(frames),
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
    }

    init?(shot: Shot, plan: ShotPlan, project: ProductionProject) {
        guard shot.model == .h3, plan.serverlessQuality != .maximum, plan.h3Variant == .ref2va,
              plan.recipe(for: shot) == .clip, plan.timedGuide == nil,
              plan.routes.allSatisfy({ $0.method != .adapter }),
              plan.renderBranches.isSubset(of: [.manualPrompts, .sparseAttention, .feta, .nag, .generationPreview]),
              plan.renderBranches.contains(.sparseAttention),
              let resolution = try? ShotFrame(shot: shot, plan: plan).resolution() else { return nil }

        // An explicit sampler, checkpoint, guidance or memory override belongs to the director.
        for (address, value) in plan.generationOverrides {
            switch (address.node, address.input) {
            case ("49", "preset") where value == .string("Full 30-step"),
                 ("49", "preset.steps") where value == .int(30),
                 ("49", "preset.sampler") where value == .string("er_sde"),
                 ("49", "preset.scheduler") where value == .string("sgm_uniform"),
                 ("49", "preset.refine_denoise"): continue
            case ("41", _), ("49", _), ("50", _), ("71", _), ("300", _), ("27", "frozen_steps"):
                return nil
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
            canvas: resolution, frames: shot.frameCount, pictures: pictures, referenceTokens: tokens, visionRows: vision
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
        guard try take.serverlessVariant == .ref2va,
              !take.isServerlessPost, request.recipeID == .clip, request.stage == .generateOnly,
              request.beats.count == 1, request.beats[0].frameCount == frames,
              request.beats[0].text.utf8.count + sharedBytes <= Self.textLimit,
              request.expectedFrameCount == frames, ShotFrame.resolution(for: request) == canvas,
              request.automaticVRAMProfile, request.batchCount == 1,
              take.inputs.filter({ $0.socket != nil }).allSatisfy({ $0.role == "refpack" }),
              windows.count == (pictures > 0 ? 1 : 0), window?.referenceTokens ?? 0 == referenceTokens,
              window?.labels.count ?? 0 == pictures,
              window?.labels.allSatisfy({ $0.hasPrefix("<Picture ") }) ?? true,
              controls["49.preset"] == .string("Full 30-step"),
              controls["49.preset.steps"] == .int(30),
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
        graph.set("49", "preset.sampler", .string("er_sde"))
        graph.set("49", "preset.scheduler", .string("sgm_uniform"))
        graph.set("50", "profile", .string("custom"))
        graph.set("50", "profile.feedforward_chunks", .int(8))
        graph.set("50", "profile.attention_head_chunks", .int(attentionGroups))
        take.request.graph = graph.nodes
    }
}
