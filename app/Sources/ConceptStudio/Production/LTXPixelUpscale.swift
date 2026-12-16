import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Frozen metadata for a managed 2× LTX-2.5 Pixel Spatial Upscaler child take promoted
/// from a chosen single-stage LTX draft. Pins the decoded source movie digest, 2× reference
/// downscale factor, exact target canvas, original-audio reuse, and pinned IC-LoRA weights.
struct LTXPixelPromotion: Codable, Equatable {
    // Set to the reviewed render worker digest only after L17 cost-per-accepted-take and visual screening pass.
    static let screenedWorkerImage: String? = nil
    static let needsL17Evidence =
        "Pixel 2× promotion stays gated until L17 cost-per-accepted-take and visual screening evidence approves it."
    static let adapterRepo = "Lightricks/LTX-2.5-22b-IC-LoRA-Pixel-Spatial-Upscaler"

    static func requireScreenedEvidence() throws {
        guard screenedWorkerImage != nil else {
            throw StudioError.message(needsL17Evidence)
        }
    }

    static let adapterRevision = "0d85601add8298d431507144d370c9aa00ac7863"
    static let adapterFile = "ltx-2.5-22b-ic-lora-pixel-spatial-upscaler-x2-1.0.safetensors"
    static let scale = 2
    static let referenceDownscaleFactor = 2.0
    static let maxTargetSide = 6208
    static let requiredNodes: Set<String> = [
        "LTXICLoRALoaderModelOnly",
        "LTXAddVideoICLoRAGuide",
        "LTXVCropGuides",
        "LoadVideo",
        "GetVideoComponents",
    ]

    struct LadderCostSummary: Equatable {
        let draftCount: Int
        let draftSpendUSD: Double
        let promotedSpendUSD: Double
        let totalSpendUSD: Double
        let unmeasuredCount: Int
    }

    let sourceTakeID: UUID
    let sourceDigest: String
    let sourceWidth: Int
    let sourceHeight: Int
    let targetWidth: Int
    let targetHeight: Int
    let referenceDownscaleFactor: Double
    let frameCount: Int
    let fps: Int
    let audioTracks: Int
    let adapterRepo: String
    let adapterRevision: String
    let adapterFile: String
    let reusesOriginalAudio: Bool

    var title: String {
        "Promote draft 2× · Pixel Spatial Upscaler"
    }

    var targetCanvas: ShotCanvas {
        ShotCanvas(width: targetWidth, height: targetHeight)
    }

    func accepts(_ media: TakeMedia) -> Bool {
        guard let first = media.presentationTimes.first else { return false }
        return media.width == targetWidth
            && media.height == targetHeight
            && media.audioTracks == audioTracks
            && media.matchesClock(count: frameCount, fps: fps, startingAt: first)
    }

    static func estimate(
        attempts: [TakeRecord],
        quote: ProductionOperationQuote,
        targetSize: ShotCanvas,
        frames: Int
    ) -> ShotRenderEstimate? {
        let intervals = attempts.compactMap { attempt -> Double? in
            guard attempt.execution.state == .done, attempt.execution.outputWasCached == false,
                  let promo = attempt.pixelPromotion,
                  promo.targetWidth == targetSize.width, promo.targetHeight == targetSize.height,
                  promo.frameCount == frames,
                  attempt.execution.podID == quote.podID,
                  attempt.cost.operationQuote?.lease == quote.lease,
                  attempt.cost.operationQuote?.combinedStart == quote.combinedStart,
                  let start = attempt.execution.remoteStartedAt,
                  let end = attempt.execution.remoteFinishedAt,
                  end > start else { return nil }
            return end.timeIntervalSince(start)
        }
        return ShotRenderEstimate.measured(intervals: intervals, rate: quote.hourlyRate)
    }

    /// Totals GPU spend across every draft take (accepted and rejected) plus the promoted result for L17.
    static func ladderCost(drafts: [TakeRecord], promoted: TakeRecord?) -> LadderCostSummary {
        var draftSpend = 0.0
        var unmeasured = 0
        for draft in drafts {
            if let usd = draft.cost.gpuCost, usd.isFinite, usd >= 0 {
                draftSpend += usd
            } else {
                unmeasured += 1
            }
        }
        var promotedSpend = 0.0
        if let promoted {
            if let usd = promoted.cost.gpuCost, usd.isFinite, usd >= 0 {
                promotedSpend = usd
            } else {
                unmeasured += 1
            }
        }
        return LadderCostSummary(
            draftCount: drafts.count,
            draftSpendUSD: draftSpend,
            promotedSpendUSD: promotedSpend,
            totalSpendUSD: draftSpend + promotedSpend,
            unmeasuredCount: unmeasured
        )
    }
}

/// Native ComfyUI LTX-2.5 single-stage Pixel Spatial Upscaler 2× workflow builder.
enum LTXPixelUpscale {
    static func template() throws -> JSONObject {
        guard let file = Bundle.module.url(
                  forResource: "ltx-pixel-upscale", withExtension: "json", subdirectory: "Cockpit"
              ),
              let nodes = try JSONValue(parsing: Data(contentsOf: file)).objectValue else {
            throw StudioError.message("The LTX-2.5 Pixel Spatial Upscaler workflow is missing from the app bundle.")
        }
        return nodes
    }

    static func validateSourceCanvas(_ sourceSize: ShotCanvas) throws -> ShotCanvas {
        guard sourceSize.width > 0, sourceSize.height > 0,
              sourceSize.width.isMultiple(of: 32), sourceSize.height.isMultiple(of: 32) else {
            throw StudioError.message(
                "Pixel 2× promotion requires a draft canvas whose width and height are positive multiples of 32."
            )
        }
        let target = ShotCanvas(
            width: sourceSize.width * LTXPixelPromotion.scale,
            height: sourceSize.height * LTXPixelPromotion.scale
        )
        guard target.width <= LTXPixelPromotion.maxTargetSide,
              target.height <= LTXPixelPromotion.maxTargetSide else {
            throw StudioError.message(
                "Doubling \(sourceSize.width) × \(sourceSize.height) exceeds the supported LTX-2.5 canvas limit."
            )
        }
        return target
    }

    static func graph(
        id: UUID,
        sourceFilename: String,
        prompt: String,
        seed: Int,
        frames: Int,
        sourceSize: ShotCanvas,
        reusesOriginalAudio: Bool
    ) throws -> JSONObject {
        guard !sourceFilename.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("Pixel 2× promotion requires a verified decoded draft movie.")
        }
        guard ShotRenderModel.ltx25.isValid(frames), frames <= ShotRenderModel.ltx25.maxFrames else {
            throw StudioError.message("Pixel 2× promotion requires a valid LTX-2.5 frame count.")
        }
        let target = try validateSourceCanvas(sourceSize)
        var draft = try H3CockpitGraph.Draft(template())
        draft.set("source", "file", .string(sourceFilename))
        draft.set("video", "width", .int(target.width))
        draft.set("video", "height", .int(target.height))
        draft.set("video", "length", .int(frames))
        draft.set("audio", "frames_number", .int(frames))
        draft.set("prompt", "text", .string(prompt))
        draft.set("noise", "noise_seed", .int(seed))
        draft.set("ic", "lora_name", .string(LTXPixelPromotion.adapterFile))
        draft.set("ic", "strength_model", .double(1.0))
        draft.set("baseReference", "latent_downscale_factor", .double(LTXPixelPromotion.referenceDownscaleFactor))
        draft.set("71", "filename_prefix", .string("ConceptStudio/" + id.uuidString))
        if reusesOriginalAudio {
            draft.connect("movie", "audio", from: "sourceFrames", output: 1)
        } else {
            draft.set("movie", "audio", nil)
        }
        return try draft.reachable(from: ["71"])
    }
}

extension TakeRecord {
    var isLTXPixelPromotion: Bool {
        origin == "pixel_upscale" || pixelPromotion != nil
    }

    var isLTXSingleStageDraft: Bool {
        guard request.renderModel == .ltx25, !isLTXPixelPromotion else { return false }
        if request.ltxSingleStageDraft == true { return true }
        return request.graph["upscale"] == nil
            && request.graph["refine"] == nil
            && request.graph["ic"] == nil
            && request.graph["lastGuide"] == nil
    }

    /// True only for a completed single-stage LTX draft eligible for one-time Pixel 2× promotion.
    var isPromotableLTXDraft: Bool {
        guard isLTXSingleStageDraft, origin == "render", finish == nil, repair == nil,
              let media = completedMovie?.media,
              ShotRenderModel.ltx25.isValid(media.frameCount),
              media.frameCount <= ShotRenderModel.ltx25.maxFrames else { return false }
        return (try? LTXPixelUpscale.validateSourceCanvas(.init(width: media.width, height: media.height))) != nil
    }
}

extension ProductionProject {
    /// Freezes a distinct managed Pixel Spatial Upscaler 2× child take bound to the chosen
    /// single-stage LTX draft's exact decoded movie. Never mutates the parent take, scene choice,
    /// or starts a base generation when the source movie or canvas is invalid.
    func freezeLTXPixelPromotion(
        sceneID: String,
        shotID: String,
        takeID: UUID,
        quote: ProductionOperationQuote? = nil,
        attempts: [TakeRecord] = []
    ) async throws -> TakeRecord {
        try requireChosenTake(takeID, shotID: shotID, sceneID: sceneID)
        let parent = try take(sceneID: sceneID, shotID: shotID, id: takeID)
        guard parent.request.renderModel == .ltx25, parent.origin == "render", parent.pixelPromotion == nil else {
            throw StudioError.message("Choose a completed single-stage LTX-2.5 draft before promoting 2×.")
        }
        guard parent.isLTXSingleStageDraft else {
            throw StudioError.message(
                "This LTX-2.5 take already ran two stages or is not a single-stage draft eligible for Pixel 2×."
            )
        }
        guard let movie = parent.completedMovie, let media = movie.media,
              let first = media.presentationTimes.first,
              media.matchesClock(count: media.frameCount, fps: FrameGrid.fps, startingAt: first),
              ShotRenderModel.ltx25.isValid(media.frameCount),
              media.frameCount <= ShotRenderModel.ltx25.maxFrames else {
            throw StudioError.message("Choose a completed 24 fps LTX-2.5 draft before promoting 2×.")
        }
        let sourceSize = ShotCanvas(width: media.width, height: media.height)
        let targetSize = try LTXPixelUpscale.validateSourceCanvas(sourceSize)
        let movieURL = try await verifyPromotableSourceMovie(
            movie, media: media, sceneID: sceneID, shotID: shotID, takeID: takeID
        )

        let retained = try retainTakeInput(
            movieURL, role: "source", slot: "Decoded draft movie", sourceID: parent.id.uuidString,
            socket: .init(node: "source", input: "file")
        )
        guard retained.digest == movie.digest else {
            throw StudioError.message("The decoded draft movie changed during preparation. Review it again.")
        }
        return try buildPixelPromotionChild(
            parent: parent, movie: movie, media: media, sourceSize: sourceSize,
            targetSize: targetSize, retained: retained, quote: quote, attempts: attempts
        )
    }

    private func buildPixelPromotionChild(
        parent: TakeRecord,
        movie: TakeOutput,
        media: TakeMedia,
        sourceSize: ShotCanvas,
        targetSize: ShotCanvas,
        retained: TakeInput,
        quote: ProductionOperationQuote?,
        attempts: [TakeRecord]
    ) throws -> TakeRecord {
        let childID = UUID()
        let prompt = parent.request.reviewedPrompt.isEmpty
            ? (parent.request.beats.first?.text ?? "")
            : parent.request.reviewedPrompt
        let reusesAudio = media.audioTracks > 0
        let graph = try LTXPixelUpscale.graph(
            id: childID,
            sourceFilename: (retained.retainedPath as NSString).lastPathComponent,
            prompt: prompt,
            seed: parent.request.seed,
            frames: media.frameCount,
            sourceSize: sourceSize,
            reusesOriginalAudio: reusesAudio
        )
        let promotion = LTXPixelPromotion(
            sourceTakeID: parent.id, sourceDigest: movie.digest,
            sourceWidth: sourceSize.width, sourceHeight: sourceSize.height,
            targetWidth: targetSize.width, targetHeight: targetSize.height,
            referenceDownscaleFactor: LTXPixelPromotion.referenceDownscaleFactor,
            frameCount: media.frameCount, fps: FrameGrid.fps, audioTracks: media.audioTracks,
            adapterRepo: LTXPixelPromotion.adapterRepo, adapterRevision: LTXPixelPromotion.adapterRevision,
            adapterFile: LTXPixelPromotion.adapterFile, reusesOriginalAudio: reusesAudio
        )
        var request = TakeRequest(
            recipeID: .clip, seed: parent.request.seed, expectedFrameCount: media.frameCount,
            graph: graph, renderModel: .ltx25, branches: [], routes: [],
            beats: parent.request.beats, reviewedPrompt: prompt,
            requestedSeconds: Double(media.frameCount) / Double(FrameGrid.fps), automaticVRAMProfile: false
        )
        request.fps = FrameGrid.fps
        var child = TakeRecord(
            takeID: childID, shotID: parent.shotID, sceneRevision: parent.sceneRevision,
            request: request, inputs: [retained]
        )
        child.origin = "pixel_upscale"
        child.parentTakeID = parent.id
        child.pixelPromotion = promotion
        if let quote {
            let estimate = LTXPixelPromotion.estimate(
                attempts: attempts, quote: quote, targetSize: targetSize, frames: media.frameCount
            )
            child.cost.operationQuote = quote
            child.cost.quoteBasis = quote.description(estimate: estimate, forTakes: true)
            child.cost.quotedJobUSD = estimate?.dollars
        }
        return child
    }

    private func verifyPromotableSourceMovie(
        _ movie: TakeOutput, media: TakeMedia, sceneID: String, shotID: String, takeID: UUID
    ) async throws -> URL {
        let movieURL: URL
        do {
            movieURL = try reviewMovieURL(movie, sceneID: sceneID, shotID: shotID, takeID: takeID)
        } catch {
            throw StudioError.message("Restore the decoded draft movie before promoting 2×.")
        }
        guard movie.byteCount > 0,
              try movieURL.resourceValues(forKeys: [.fileSizeKey]).fileSize == movie.byteCount,
              try RunArtifacts.sha256(of: movieURL) == movie.digest else {
            throw StudioError.message("Restore the original decoded draft movie before promoting 2×.")
        }
        let timeline = try await MediaEditor.videoTimeline(url: movieURL)
        guard timeline.times.count == media.frameCount else {
            throw StudioError.message("The decoded draft movie’s frame count no longer matches its receipt.")
        }
        return movieURL
    }
}

extension StudioSession {
    func queueLTXPixelPromotion(
        sceneID: String,
        shotID: String,
        takeID: UUID,
        in project: ProductionProject,
        quote: ProductionOperationQuote,
        transport: URLSession = .shared
    ) async throws {
        try LTXPixelPromotion.requireScreenedEvidence()
        try project.requireWritableScene(sceneID)
        let prior = (try? project.takes(sceneID: sceneID, shotID: shotID)) ?? []
        let child = try await project.freezeLTXPixelPromotion(
            sceneID: sceneID, shotID: shotID, takeID: takeID, quote: quote, attempts: prior
        )
        try await queueOperations([child], sceneID: sceneID, in: project, quote: quote, transport: transport) {
            try project.requireWritableScene(sceneID)
            try project.requireChosenTake(takeID, shotID: shotID, sceneID: sceneID)
        }
    }
}
