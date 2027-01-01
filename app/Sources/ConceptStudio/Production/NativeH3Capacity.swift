import Foundation
import PrevisCore

/// What one H3 take asks of the RTX 5090 worker. Memory decides which takes it gets. Nothing here bans a length,
/// a shape, a speed or a number of RefPacks.
///
/// The lines are fitted to the whole-card peaks in `pod/render/H3-GPU-SELECTION.md`. If a take ever runs out of
/// memory on this card, record its rows and peak there, then lower `limit` or refit the line it contradicts.
struct NativeH3Load: Equatable {
    let canvas: ShotCanvas
    let frames: Int
    let referenceTokens: Int
    let visionRows: Int
    let textBytes: Int
    let hasSpeedAdapter: Bool

    /// GiB. The fullest take to finish peaked at 31.06, and the card had 31.36 to give.
    static let limit = 31.25
    /// GiB. Splitting attention into eight groups costs about 3% in time, so only do it when memory is short.
    private static let comfortable = 29.84

    private var videoRows: Int {
        FrameGrid.videoLatents(for: frames) * (canvas.width / 32) * (canvas.height / 32)
    }

    /// Every row in one transformer call, in thousands. References enter twice, as latents and through the prompt.
    private var rows: Double {
        // Three bytes is one Chinese character or most of an English word. Leave room for what the writer adds.
        let text = max(textBytes, 4096) / 3
        let sound = 2 * Int((Double(frames) * 40 / 24).rounded())
        return Double(videoRows + sound + text + referenceTokens + visionRows) / 1000
    }

    private func peak(groups: Int) -> Double {
        let sampling = (groups == 1 ? 20.4 + 0.1232 * rows : 20.3 + 0.0915 * rows) + (hasSpeedAdapter ? 1.8 : 0)
        let reading = 16.9 + 0.00053 * Double(visionRows)
        return max(sampling, reading)
    }

    var attentionGroups: Int {
        peak(groups: 1) <= Self.comfortable ? 1 : 8
    }

    /// The highest expected use of the card, in GiB.
    var peak: Double {
        peak(groups: attentionGroups)
    }

    var fits: Bool {
        peak <= Self.limit
    }

    /// Expected seconds on a warm worker, with delivery and without the queue. Sampling is fitted to takes of 5 to 15
    /// seconds at 0.5 to 1 MP. Cards of the same kind differ by up to 16%.
    func seconds(_ speed: NativeH3Speed) -> Int {
        let video = Double(videoRows) / 1000
        let full = 2.21 * video + 0.0287 * video * video + 2.09 * video * Double(referenceTokens) / 4200
        let share = Double(speed.steps) / 30 * (hasSpeedAdapter ? 1.1 : 1) * (speed.reusesMiddleBlocks ? 0.73 : 1)
        let megapixels = Double(canvas.width * canvas.height) / 1_000_000
        return Int((6 + 0.055 * Double(frames) * megapixels + full * share).rounded())
    }

    /// When to stop a take that hangs. A worker's first take spent up to 140 seconds more on loading.
    func limit(_ speed: NativeH3Speed) -> TimeInterval {
        let slow = 1.5 * Double(seconds(speed)) + 240
        return min(ServerlessRenderRoute.nativeH3.timeout, (slow / 60).rounded(.up) * 60)
    }

    static func limit(for request: TakeRequest) -> TimeInterval? {
        guard let speed = NativeH3Speed(graph: .init(request.graph)),
              let canvas = ShotFrame.resolution(for: request) else { return nil }
        return Self(
            canvas: canvas, frames: request.expectedFrameCount,
            referenceTokens: request.refPackWindows?.first?.referenceTokens ?? 0, visionRows: 0, textBytes: 0,
            hasSpeedAdapter: speed.preset == .pika
        ).limit(speed)
    }
}
