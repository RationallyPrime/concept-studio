import Foundation

extension ShotPlan {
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
