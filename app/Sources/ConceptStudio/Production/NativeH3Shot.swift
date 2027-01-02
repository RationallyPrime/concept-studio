import ConceptCore
import Foundation
import PrevisCore

/// A reviewed single-beat workload, with or without RefPacks. Only this route changes the stock model pins.
struct NativeH3Shot: Equatable {
    static let checkpoint = "Minimax-h3_Singularity_ref2va_v2_pruned_int8_convrot_r2.safetensors"
    static let locations = ["EUR-IS-2", "EUR-IS-1", "EUR-NO-1"]

    let load: NativeH3Load
    /// Pictures and voices, in the order the worker numbers them.
    let references: Int
    let speed: NativeH3Speed

    /// Why a shot needs the RTX PRO 6000. The render review shows this sentence.
    struct Reason: Error, Equatable {
        let text: String
        init(_ text: String) {
            self.text = text
        }
    }

    var attentionGroups: Int {
        load.attentionGroups
    }

    /// Expected seconds on a warm worker. Excludes queue time.
    var referenceSeconds: Int {
        load.seconds(speed)
    }

    var limit: TimeInterval {
        load.limit(speed)
    }

    init?(
        canvas: ShotCanvas, frames: Int, references: Int, referenceTokens: Int, visionRows: Int,
        textBytes: Int = 0, speed: NativeH3Speed
    ) {
        let load = NativeH3Load(
            canvas: canvas, frames: frames, referenceTokens: referenceTokens, visionRows: visionRows,
            textBytes: textBytes, hasSpeedAdapter: speed.preset == .pika
        )
        guard canvas.isValid, Self.frameRange.contains(frames), FrameGrid.isValid(frames), load.fits,
              (references == 0) == (referenceTokens == 0) else { return nil }
        self.load = load
        self.references = references
        self.speed = speed
    }

    private static let frameRange = 124 ... 362

    init?(shot: Shot, plan: ShotPlan, project: ProductionProject) {
        guard let fit = try? Self.check(shot: shot, plan: plan, project: project) else { return nil }
        self = fit
    }

    static func largerCardReason(shot: Shot, plan: ShotPlan?, project: ProductionProject) -> String? {
        guard let plan else { return nil }
        do throws(Reason) {
            _ = try check(shot: shot, plan: plan, project: project)
            return nil
        } catch { return error.text }
    }

    static func check(shot: Shot, plan: ShotPlan, project: ProductionProject) throws(Reason) -> Self {
        guard shot.model == .h3 else { throw Reason("This shot uses another video model.") }
        guard plan.serverlessQuality != .maximum else { throw Reason("Maximum quality uses the RTX PRO 6000.") }
        guard plan.routes.allSatisfy({ $0.method != .adapter }) else {
            throw Reason("The RTX 5090 worker can’t load adapters.")
        }
        guard plan.recipe(for: shot) == .clip, shot.frameCount <= frameRange.upperBound else {
            throw Reason("The RTX 5090 worker renders one beat of up to 15 seconds.")
        }
        guard shot.frameCount >= frameRange.lowerBound else {
            throw Reason("The RTX 5090 worker needs at least five seconds.")
        }
        guard plan.renderBranches.contains(.sparseAttention) else {
            throw Reason("The RTX 5090 worker needs sparse attention, which is off.")
        }
        guard plan.timedGuide == nil, plan.renderBranches.isSubset(of: [
            .manualPrompts, .sparseAttention, .feta, .nag, .generationPreview,
        ]) else {
            throw Reason("The RTX 5090 worker can’t use a first or last frame, a guide or a second pass.")
        }
        guard let speed = NativeH3Speed(plan: plan) else {
            throw Reason("The RTX 5090 worker doesn’t have this speed setting.")
        }
        // An explicit sampler, checkpoint, guidance or memory override belongs to the director.
        guard !plan.generationOverrides.keys.contains(where: {
            ["41", "50", "71", "300"].contains($0.node) || ($0.node == "27" && $0.input == "frozen_steps")
        }) else { throw Reason("An Advanced setting for the model, guidance or memory needs the RTX PRO 6000.") }
        guard let canvas = try? ShotFrame(shot: shot, plan: plan).resolution(), canvas.isValid,
              FrameGrid.isValid(shot.frameCount) else { throw Reason("Check the shot’s size and length in Setup.") }

        var references = 0, tokens = 0, vision = 0
        var textBytes = plan.shotText(for: shot).utf8.count + plan.sharedPromptFields.reduce(0) { $0 + $1.utf8.count }
        let count = plan.routes.count(where: { $0.method == .refpack })
        if count > 0 {
            guard let selection = try? project.resolvedRefPackSelection(for: plan.routes),
                  selection.records.count == count,
                  let map = try? ReferenceAssetSafetensors.previewSceneMap(
                      entries: selection.entries, bundleName: "shot"
                  ),
                  !map.groups.isEmpty, map.groups.allSatisfy({ $0.tokens > 0 }) else {
                throw Reason("A RefPack couldn’t be read to check its size.")
            }
            guard let rows = map.imageVisionRows else {
                throw Reason("The RTX 5090 worker can’t use a RefPack made from video.")
            }
            vision = rows
            textBytes += map.groups.reduce(0) { $0 + $1.description.utf8.count }
            references = map.groups.flatMap(\.entryKinds).count
            tokens = map.totalTokens
        }
        guard let fit = Self(
            canvas: canvas, frames: shot.frameCount, references: references, referenceTokens: tokens,
            visionRows: vision, textBytes: textBytes, speed: speed
        ) else { throw Reason("This size, length and set of RefPacks needs more memory than the RTX 5090 has.") }
        return fit
    }

    /// Apply once, before the graph is saved and before any Hub transfer or queue submission.
    func prepare(_ take: inout TakeRecord) throws {
        let request = take.request
        let windows = request.refPackWindows ?? []
        let window = windows.first
        let controls = request.controls
        let canvas = load.canvas, frames = load.frames
        let sharedBytes = ["style", "music", "soundscape", "reference_sections"].reduce(0) { total, field in
            total + (controls["35." + field]?.stringValue?.utf8.count ?? 0)
        }
        guard try [.fl2va, .ref2va].contains(take.serverlessVariant),
              !take.isServerlessPost, request.recipeID == .clip, request.stage == .generateOnly,
              request.beats.count == 1, request.beats[0].frameCount == frames,
              request.expectedFrameCount == frames, ShotFrame.resolution(for: request) == canvas,
              request.automaticVRAMProfile, request.batchCount == 1,
              take.inputs.filter({ $0.socket != nil }).allSatisfy({ $0.role == "refpack" }),
              windows.count == (references > 0 ? 1 : 0), window?.referenceTokens ?? 0 == load.referenceTokens,
              window?.labels.count ?? 0 == references,
              window?.labels.allSatisfy({ $0.hasPrefix("<Picture ") || $0.hasPrefix("<Audio ") }) ?? true,
              controls["300.sparse_attention"] == .string("sol-attn")
        else { throw StudioError.message("This shot changed. Review the render quality and cost again.") }

        // Count the finished prompt. The optional writer may have made it longer than the one reviewed.
        let written = NativeH3Load(
            canvas: canvas, frames: frames, referenceTokens: load.referenceTokens, visionRows: load.visionRows,
            textBytes: request.beats[0].text.utf8.count + sharedBytes, hasSpeedAdapter: load.hasSpeedAdapter
        )
        guard written.fits else {
            throw StudioError.message("The finished prompt is too long for the RTX 5090. Shorten the shot’s text.")
        }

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
        speed.apply(to: &graph)
        guard speed.matches(graph) else {
            throw StudioError.message("The speed settings changed. Review the worker and cost again.")
        }
        graph.set("50", "profile", .string("custom"))
        graph.set("50", "profile.feedforward_chunks", .int(8))
        graph.set("50", "profile.attention_head_chunks", .int(written.attentionGroups))
        take.request.graph = graph.nodes
    }
}
