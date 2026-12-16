import ConceptCore
import Foundation
import PrevisCore

struct ShotWindowTiming {
    let beatFrames: [Int]
    let windowSeconds: Double
    let handOverSeconds: Double
    let windowLatents: Int
}

extension ShotPlan {
    private static let windowCap = ShotRecipe.clipLimit
    static let windowOverlap = 3.0
    static let windowCapLatents = FrameGrid.videoLatents(for: Int(windowCap * Double(FrameGrid.fps)))
    static let windowOverlapLatents = Int(
        (windowOverlap * Double(FrameGrid.fps) / FrameGrid.framesPerLatent).rounded(.toNearestOrEven)
    )
    private static let capAddress = H3CockpitFieldAddress(node: "27", input: "continuity.max_window_seconds")
    private static let overlapAddress = H3CockpitFieldAddress(node: "27", input: "continuity.overlap_seconds")

    /// Beat lengths, the window length, and the hand-over: how far into each later beat the window before still
    /// reaches, which under the lead hand-off owns the sound there, so the prompt writer keeps lines out of it.
    func promptTiming(for shot: Shot) throws -> ShotWindowTiming {
        guard hasValidDuration(for: shot) else { throw StudioError.message(Self.durationError) }
        let framesPerSecond = Double(FrameGrid.fps)
        guard recipe(for: shot) == .longTake
        else {
            return ShotWindowTiming(
                beatFrames: [shot.frameCount], windowSeconds: Double(shot.frameCount) / framesPerSecond,
                handOverSeconds: Self.windowOverlap, windowLatents: FrameGrid.videoLatents(for: shot.frameCount)
            )
        }

        // Match MMH3LongTake: the cap rounds down to the H3 grid, and the window rounds up
        // to a multiple of five video latents.
        let latents = FrameGrid.videoLatents(for: shot.frameCount)
        let overlap = Self.windowOverlapLatents
        for count in 2 ..< (H3CockpitGraph.shotCountRange.upperBound + 1) {
            let required = latents + (count - 1) * overlap
            let block = count * FrameGrid.latentCadence
            let window = (required + block - 1) / block * FrameGrid.latentCadence
            if window > Self.windowCapLatents { continue }
            var beats = (0 ..< count).map { (shot.frameCount * ($0 + 1)) / count - (shot.frameCount * $0) / count }
            if Self.windowsCoverBeats(beats, latents: latents, window: window, overlap: overlap) {
                // Preserve the same sampling windows. Only the prompt boundaries move.
                if let starts = h3BeatStarts {
                    let cuts = [0] + starts + [shot.frameCount]
                    guard starts.count == count - 1, zip(cuts, cuts.dropFirst()).allSatisfy({ $0 < $1 }) else {
                        throw StudioError.message("Beat starts no longer fit this take. Restore even spacing in Setup.")
                    }
                    beats = zip(cuts, cuts.dropFirst()).map { $1 - $0 }
                    guard Self.windowsCoverBeats(beats, latents: latents, window: window, overlap: overlap) else {
                        throw StudioError
                            .message("Each beat must own one H3 window. Move the start closer to even spacing.")
                    }
                }
                let handOver = Self.handOverSeconds(beats, latents: latents, window: window, overlap: overlap)
                return ShotWindowTiming(
                    beatFrames: beats, windowSeconds: Double(window) * FrameGrid.framesPerLatent / framesPerSecond,
                    handOverSeconds: handOver, windowLatents: window
                )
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
        guard let layouts = windowLayouts(count: beatFrames.count, latents: latents, window: window, overlap: overlap)
        else { return false }
        let cuts = latentCuts(for: beatFrames, latents: latents)
        for starts in layouts {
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

    /// The furthest decoded frame past a beat cut that the window before covers, in seconds, rounded up to a tenth
    /// and never under the overlap setting. A staggered inner window starts up to the largest stagger phase later
    /// than planned (H3 Forge max_stagger_phase), so its end moves as far.
    static func handOverSeconds(_ beatFrames: [Int], latents: Int, window: Int, overlap: Int) -> Double {
        guard let layouts = windowLayouts(count: beatFrames.count, latents: latents, window: window, overlap: overlap)
        else { return windowOverlap }
        let phase = max(0, min(overlap, window - overlap - 1))
        let cuts = latentCuts(for: beatFrames, latents: latents)
        var reach = 0
        for starts in layouts {
            for index in starts.indices.dropLast() {
                let end = starts[index] + window + (index > 0 ? phase : 0)
                reach = max(reach, FrameGrid.decodedFrame(end) - FrameGrid.decodedFrame(cuts[index + 1]))
            }
        }
        return max(windowOverlap, (Double(reach) / Double(FrameGrid.fps) * 10).rounded(.up) / 10)
    }

    /// H3Forge's window starts for the even spread and for the cadence-snapped phase-zero plan, or nil when
    /// `count` windows of this size cannot cover the take.
    private static func windowLayouts(count beats: Int, latents: Int, window: Int, overlap: Int) -> [[Int]]? {
        let stride = window - overlap, last = latents - window
        guard stride > 0, last > 0 else { return nil }
        let count = 1 + (last + stride - 1) / stride
        guard count == beats else { return nil }
        let even = (0 ..< count).map { Int((Double($0 * last) / Double(count - 1)).rounded(.toNearestOrEven)) }
        return [even, shiftedStarts(even, stride: stride, phase: 0, snap: true)]
    }

    /// The windows that can share latent frames with each beat, using the same phase-zero
    /// anchor and stagger phases as H3Forge. Each beat owns exactly one window in app plans.
    static func windowStarts(_ timing: ShotWindowTiming, stagger: Bool) -> [[Int]] {
        let latents = FrameGrid.videoLatents(for: timing.beatFrames.reduce(0, +))
        let window = timing.windowLatents
        let overlap = windowOverlapLatents
        let count = timing.beatFrames.count
        guard let anchors = windowLayouts(count: count, latents: latents, window: window, overlap: overlap)
        else { return [[0]] }
        let stride = window - overlap
        let maxPhase = stagger ? max(0, min(overlap, stride - 1)) : 0
        let even = (0 ... maxPhase).map { shiftedStarts(anchors[0], stride: stride, phase: $0) }
        let snapped = (0 ... maxPhase).map { shiftedStarts(anchors[1], stride: stride, phase: $0) }
        return Set(snapped).count < Set(even).count ? even : snapped
    }

    static func overlappingWindows(_ timing: ShotWindowTiming, stagger: Bool) -> [Set<Int>] {
        let count = timing.beatFrames.count
        let window = timing.windowLatents
        var neighbors = Array(repeating: Set<Int>(), count: count)
        for starts in windowStarts(timing, stagger: stagger) {
            for left in starts.indices {
                for right in starts.indices.dropFirst(left + 1) where starts[right] < starts[left] + window {
                    neighbors[left].insert(right)
                    neighbors[right].insert(left)
                }
            }
        }
        return neighbors
    }

    private static func shiftedStarts(_ anchor: [Int], stride: Int, phase: Int, snap: Bool = false) -> [Int] {
        let last = anchor[anchor.count - 1]
        var starts = [0]
        for i in 1 ..< anchor.count - 1 {
            let remaining = anchor.count - 1 - i
            let lower = max(starts[i - 1] + 1, last - remaining * stride)
            let upper = min(starts[i - 1] + stride, last - remaining)
            var candidate = min(upper, max(lower, anchor[i] + phase))
            if snap {
                let cadence = FrameGrid.latentCadence
                let firstGrid = (lower + cadence - 1) / cadence * cadence, lastGrid = upper / cadence * cadence
                let grid = Int((Double(candidate) / Double(cadence)).rounded(.toNearestOrEven)) * cadence
                if firstGrid <= lastGrid { candidate = min(lastGrid, max(firstGrid, grid)) }
            }
            starts.append(candidate)
        }
        return starts + [last]
    }

    static func latentCuts(for beats: [Int], latents: Int) -> [Int] {
        // H3 FRAME_PER_TOKEN is (1, 4, 4, 4, 4); nearest token boundary wins.
        let decoded = (0 ... latents).map(FrameGrid.decodedFrame)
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
