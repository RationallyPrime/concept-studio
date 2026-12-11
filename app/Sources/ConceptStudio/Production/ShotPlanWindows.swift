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
    static let windowCapLatents = videoLatents(for: Int(windowCap * Double(FrameGrid.fps)))
    private static let windowOverlapLatents = Int((windowOverlap * Double(FrameGrid.fps) * 5 / 17)
        .rounded(.toNearestOrEven))
    private static let capAddress = H3CockpitFieldAddress(node: "27", input: "continuity.max_window_seconds")
    private static let overlapAddress = H3CockpitFieldAddress(node: "27", input: "continuity.overlap_seconds")

    static func videoLatents(for frames: Int) -> Int {
        (frames - 5) / 17 * 5 + 2
    }

    /// Beat lengths, the window length, and the hand-over: how far into each later beat the window before still
    /// reaches, which under the lead hand-off owns the sound there, so the prompt writer keeps lines out of it.
    func promptTiming(for shot: Shot, minimumWindows: Int = 2) throws -> ShotWindowTiming {
        guard hasValidDuration(for: shot) else { throw StudioError.message(Self.durationError) }
        let framesPerSecond = Double(FrameGrid.fps)
        guard recipe(for: shot) == .longTake
        else {
            return ShotWindowTiming(
                beatFrames: [shot.frameCount], windowSeconds: Double(shot.frameCount) / framesPerSecond,
                handOverSeconds: Self.windowOverlap, windowLatents: Self.videoLatents(for: shot.frameCount)
            )
        }

        // Match MMH3LongTake: the cap rounds down to the H3 grid, and the window rounds up
        // to a multiple of five video latents.
        let latents = Self.videoLatents(for: shot.frameCount)
        let overlap = Self.windowOverlapLatents
        for count in minimumWindows ..< (H3CockpitGraph.shotCountRange.upperBound + 1) {
            let required = latents + (count - 1) * overlap
            let window = (required + count * 5 - 1) / (count * 5) * 5
            if window > Self.windowCapLatents { continue }
            let beats = (0 ..< count).map { (shot.frameCount * ($0 + 1)) / count - (shot.frameCount * $0) / count }
            if Self.windowsCoverBeats(beats, latents: latents, window: window, overlap: overlap) {
                let handOver = Self.handOverSeconds(beats, latents: latents, window: window, overlap: overlap)
                return ShotWindowTiming(
                    beatFrames: beats, windowSeconds: Double(window) * 17 / 5 / framesPerSecond,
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

    func clipBudgetCapLatents(for frames: Int, graph: H3CockpitGraph) -> Int {
        var effective = overrides
        applyWindowSettings(recipe: .clip, frames: frames, graph: graph, overrides: &effective)
        // A 15-second clip snaps to 362 frames, the renderer's longest trained window.
        let trainedFrames = Self.frameCount(seconds: Self.windowCap)
        let cap = graph.value(at: Self.capAddress, overrides: effective)?.doubleValue
        let capFrames = cap.map { Int(min($0 * Double(FrameGrid.fps), Double(trainedFrames))) } ?? trainedFrames
        return Self.videoLatents(for: capFrames)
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
                reach = max(reach, decodedFrame(end) - decodedFrame(cuts[index + 1]))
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
    static func overlappingWindows(_ timing: ShotWindowTiming, stagger: Bool) -> [Set<Int>] {
        let latents = videoLatents(for: timing.beatFrames.reduce(0, +))
        let window = timing.windowLatents
        let overlap = windowOverlapLatents
        let count = timing.beatFrames.count
        guard let anchors = windowLayouts(count: count, latents: latents, window: window, overlap: overlap)
        else { return Array(repeating: [], count: count) }
        let stride = window - overlap
        let maxPhase = stagger ? max(0, min(overlap, stride - 1)) : 0
        let even = Set((0 ... maxPhase).map { shiftedStarts(anchors[0], stride: stride, phase: $0) })
        let snapped = Set((0 ... maxPhase).map { shiftedStarts(anchors[1], stride: stride, phase: $0) })
        var neighbors = Array(repeating: Set<Int>(), count: count)
        for starts in snapped.count < even.count ? even : snapped {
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
                let firstGrid = (lower + 4) / 5 * 5, lastGrid = upper / 5 * 5
                let grid = Int((Double(candidate) / 5).rounded(.toNearestOrEven)) * 5
                if firstGrid <= lastGrid { candidate = min(lastGrid, max(firstGrid, grid)) }
            }
            starts.append(candidate)
        }
        return starts + [last]
    }

    private static func decodedFrame(_ latent: Int) -> Int {
        latent / 5 * 17 + [0, 1, 5, 9, 13][latent % 5]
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
