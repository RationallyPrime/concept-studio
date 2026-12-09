import Foundation
import ShotsMedia

struct ReferenceVisualEstimate: Equatable, Sendable {
    let refPackWidth: Int
    let refPackTokens: Int
    let refModWidth: Int
    let refModTokens: Int
}

struct ReferenceBudgetSummary: Equatable, Sendable {
    static let h3Ceiling = H3ReferenceBudget.shared.h3AttentionTokenCeiling
    static let defaultRefModCeiling = H3ReferenceBudget.shared.refmodMaxTokens

    let refPackVisualTokens: Int
    let refModVisualTokens: Int
    /// Audio tokens in the RefPack, which encodes the whole clip.
    let audioTokens: Int
    /// Audio tokens in the RefMod, which the encoder truncates to `refModMaxAudioSeconds`.
    let refModAudioTokens: Int
    let refModCeiling: Int
    let h3Ceiling: Int

    var refPackTotalTokens: Int {
        refPackVisualTokens + audioTokens
    }

    var refModTotalTokens: Int {
        refModVisualTokens + refModAudioTokens
    }

    var exceedsRefModCeiling: Bool {
        refModCeiling > 0 && refModTotalTokens > refModCeiling
    }

    var exceedsH3Ceiling: Bool {
        refPackTotalTokens > h3Ceiling
    }
}

enum ReferenceTokenCalculator {
    private static let settings = H3ReferenceBudget.shared
    private static let video = ModelTable.shared.nativeRecipeRow(.minimaxH3)!.video!
    static let videoFPS = Double(video.fixedFPS!)
    static let minimumVideoFrames = video.first

    private static func alignedEdge(_ edge: Double) -> Int {
        let multiple = settings.spatialMultiple
        return max(1, Int((edge / Double(multiple)).rounded(.toNearestOrEven))) * multiple
    }

    private static func resized(width: Int, height: Int, scale: Double) -> (width: Int, height: Int) {
        let w = alignedEdge(Double(width) * scale), h = alignedEdge(Double(height) * scale)
        let floor = settings.minimumVaeEdge
        guard min(w, h) < floor else { return (w, h) }
        let increase = Double(floor) / Double(min(w, h))
        return (max(floor, alignedEdge(Double(w) * increase)), max(floor, alignedEdge(Double(h) * increase)))
    }

    static func refPackResizeArea(
        width: Int,
        height: Int,
        megapixels: Double,
        shortEdgeCap: Int?
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let area = Double(width) * Double(height)
        let targetArea = max(0.01, megapixels) * 1_000_000.0
        var scale = min(1.0, sqrt(targetArea / area))
        if let shortEdgeCap {
            scale = min(scale, Double(shortEdgeCap) / Double(min(width, height)))
        }
        return resized(width: width, height: height, scale: scale)
    }

    static func refModResizeShortEdge(
        width: Int,
        height: Int,
        shortEdge: Int
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (0, 0) }
        let scale = min(1.0, Double(max(settings.minimumVaeEdge, shortEdge)) / Double(min(width, height)))
        return resized(width: width, height: height, scale: scale)
    }

    static func alignRefPackVideoFrames(
        frameCount: Int,
        fps: Double,
        policy: RefPackVideoFramePolicy
    ) -> Int {
        let safeFPS = fps > 0 ? fps : videoFPS
        let frames = max(video.first, Int((Double(max(2, frameCount)) * videoFPS / safeFPS).rounded(.toNearestOrEven)))
        let remainder = (frames - video.first) % video.step
        if policy == .padFinalFrame, remainder != 0 { return frames + video.step - remainder }
        return frames - remainder
    }

    private static func latentFrames(_ frames: Int) -> Int {
        guard frames >= video.first else { return 1 }
        return settings.latentFramesFirst + ((frames - video.first) / video.step) * settings.latentFramesStep
    }

    static func estimateStill(
        width: Int,
        height: Int,
        referenceMegapixels: Double = ConceptReferenceConfig.defaultReferenceMegapixels,
        refModResolution: Int = ConceptReferenceConfig.defaultRefModResolution
    ) -> ReferenceVisualEstimate {
        estimate(
            width: width, height: height, referenceMegapixels: referenceMegapixels, refModResolution: refModResolution,
            packFrames: 1, modFrames: 1, shortEdgeCap: settings.refpackShortEdgeCap
        )
    }

    static func estimateVideo(
        width: Int,
        height: Int,
        frameCount: Int,
        fps: Double = videoFPS,
        referenceMegapixels: Double = ConceptReferenceConfig.defaultReferenceMegapixels,
        refModResolution: Int = ConceptReferenceConfig.defaultRefModResolution,
        policy: RefPackVideoFramePolicy = .padFinalFrame
    ) -> ReferenceVisualEstimate {
        let aligned = alignRefPackVideoFrames(frameCount: frameCount, fps: fps, policy: policy)
        return estimate(
            width: width, height: height, referenceMegapixels: referenceMegapixels, refModResolution: refModResolution,
            packFrames: latentFrames(aligned), modFrames: latentFrames(frameCount), shortEdgeCap: nil
        )
    }

    private static func estimate(
        width: Int, height: Int, referenceMegapixels: Double, refModResolution: Int,
        packFrames: Int, modFrames: Int, shortEdgeCap: Int?
    ) -> ReferenceVisualEstimate {
        let pack = refPackResizeArea(
            width: width,
            height: height,
            megapixels: referenceMegapixels,
            shortEdgeCap: shortEdgeCap
        )
        let mod = refModResizeShortEdge(width: width, height: height, shortEdge: refModResolution)
        func tokens(_ size: (width: Int, height: Int), frames: Int) -> Int {
            frames * (size.width / settings.spatialMultiple) * (size.height / settings.spatialMultiple)
        }
        return ReferenceVisualEstimate(
            refPackWidth: pack.width, refPackTokens: tokens(pack, frames: packFrames),
            refModWidth: mod.width, refModTokens: tokens(mod, frames: modFrames)
        )
    }

    static func estimateAudioTokens(durationSeconds: Double, maxSeconds: Double? = nil) -> Int {
        guard durationSeconds > 0, durationSeconds.isFinite else { return 0 }
        let clamped = maxSeconds.map { min(durationSeconds, $0) } ?? durationSeconds
        let ticks = max(1, Int(ceil(clamped * Double(settings.audioSampleRate) / Double(settings.audioHopLength))))
        return ticks * settings.audioTokensPerTick
    }

    static func budgetSummary(
        estimates: [ReferenceVisualEstimate],
        audioDurationSeconds: Double?,
        refModCeiling: Int = ReferenceBudgetSummary.defaultRefModCeiling,
        h3Ceiling: Int = ReferenceBudgetSummary.h3Ceiling
    ) -> ReferenceBudgetSummary {
        let rpVisual = estimates.reduce(0) { $0 + $1.refPackTokens }
        let rmVisual = estimates.reduce(0) { $0 + $1.refModTokens }
        let audio = audioDurationSeconds.map { estimateAudioTokens(durationSeconds: $0) } ?? 0
        let refModAudio = audioDurationSeconds.map {
            estimateAudioTokens(durationSeconds: $0, maxSeconds: settings.refmodMaxAudioSeconds)
        } ?? 0
        return ReferenceBudgetSummary(
            refPackVisualTokens: rpVisual,
            refModVisualTokens: rmVisual,
            audioTokens: audio,
            refModAudioTokens: refModAudio,
            refModCeiling: refModCeiling,
            h3Ceiling: h3Ceiling
        )
    }
}
