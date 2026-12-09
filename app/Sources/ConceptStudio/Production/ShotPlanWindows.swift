import ConceptCore
import Foundation
import PrevisCore

extension ShotPlan {
    private static let windowCap = ShotRecipe.clipLimit
    private static let windowOverlap = 3.0
    private static let capAddress = H3CockpitFieldAddress(node: "27", input: "continuity.max_window_seconds")
    private static let overlapAddress = H3CockpitFieldAddress(node: "27", input: "continuity.overlap_seconds")

    func promptTiming(for shot: Shot) throws -> (beatFrames: [Int], windowSeconds: Double) {
        guard hasValidDuration(for: shot) else { throw StudioError.message(Self.durationError) }
        let framesPerSecond = Double(FrameGrid.fps)
        guard recipe(for: shot) == .longTake
        else { return ([shot.frameCount], Double(shot.frameCount) / framesPerSecond) }

        // Match MMH3LongTake: the cap rounds down to the H3 grid, and the window rounds up
        // to a multiple of five video latents.
        let latents = (shot.frameCount - 5) / 17 * 5 + 2
        let capLatents = (Int(Self.windowCap * Double(FrameGrid.fps)) - 5) / 17 * 5 + 2
        let overlap = Int((Self.windowOverlap * Double(FrameGrid.fps) * 5 / 17).rounded(.toNearestOrEven))
        for count in 2 ... H3CockpitGraph.shotCountRange.upperBound {
            let required = latents + (count - 1) * overlap
            let window = (required + count * 5 - 1) / (count * 5) * 5
            if window > capLatents { continue }
            let beats = (0 ..< count).map { (shot.frameCount * ($0 + 1)) / count - (shot.frameCount * $0) / count }
            if Self.windowsCoverBeats(beats, latents: latents, window: window, overlap: overlap) {
                return (beats, Double(window) * 17 / 5 / framesPerSecond)
            }
        }
        throw StudioError.message("The saved timing settings cannot cover this duration. Shorten the shot.")
    }

    func applyWindowSettings(
        recipe: ShotRecipe, frames: Int, graph: H3CockpitGraph, overrides: inout H3CockpitGraph.Overrides
    ) {
        if recipe == .longTake {
            overrides[Self.capAddress] = .double(Self.windowCap)
            overrides[Self.overlapAddress] = .double(Self.windowOverlap)
        } else {
            // A saved clip cap can be shorter than its single window, including the snapped 15 s clip.
            let seconds = Double(frames) / Double(FrameGrid.fps)
            if let cap = graph.value(at: Self.capAddress, overrides: overrides)?.doubleValue, cap < seconds {
                overrides[Self.capAddress] = .double(seconds.nextUp)
            }
        }
    }

    /// H3Forge assigns each window to the beat with the most shared video latents, with an
    /// earlier beat winning a tie. A staggered run can use the even or the cadence-snapped
    /// phase-zero layout. Admit a plan only when both give every beat exactly one window.
    static func windowsCoverBeats(_ beatFrames: [Int], latents: Int, window: Int, overlap: Int) -> Bool {
        let stride = window - overlap, last = latents - window
        guard stride > 0, last > 0 else { return false }
        let count = 1 + (last + stride - 1) / stride
        guard count == beatFrames.count else { return false }
        let cuts = latentCuts(for: beatFrames, latents: latents)
        let even = (0 ..< count).map { Int((Double($0 * last) / Double(count - 1)).rounded(.toNearestOrEven)) }
        var snapped = [0]
        for i in 1 ..< count - 1 {
            let remaining = count - 1 - i
            let lower = max(snapped[i - 1] + 1, last - remaining * stride)
            let upper = min(snapped[i - 1] + stride, last - remaining)
            let firstGrid = (lower + 4) / 5 * 5, lastGrid = upper / 5 * 5
            let candidate = min(upper, max(lower, even[i]))
            let grid = Int((Double(candidate) / 5).rounded(.toNearestOrEven)) * 5
            snapped.append(firstGrid <= lastGrid ? min(lastGrid, max(firstGrid, grid)) : candidate)
        }
        snapped.append(last)
        for starts in [even, snapped] {
            for (beat, start) in starts.enumerated() {
                let end = start + window
                let shared = min(end, cuts[beat + 1]) - max(start, cuts[beat])
                for other in beatFrames.indices where other != beat {
                    let competitor = min(end, cuts[other + 1]) - max(start, cuts[other])
                    if competitor >= shared { return false }
                }
            }
        }
        return true
    }

    private static func latentCuts(for beats: [Int], latents: Int) -> [Int] {
        // H3 FRAME_PER_TOKEN is (1, 4, 4, 4, 4); nearest token boundary wins.
        let decoded = (0 ... latents).map { latent in latent / 5 * 17 + [0, 1, 5, 9, 13][latent % 5] }
        var target = 0
        var cuts = [0]
        for beat in beats.dropLast() {
            target += beat
            let next = decoded.indices.min { abs(decoded[$0] - target) < abs(decoded[$1] - target) } ?? 0
            cuts.append(next)
        }
        return cuts + [latents]
    }
}
