import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension H3VideoVariant {
    /// When to stop one RTX PRO 6000 render. This only guards against a job that hangs, so it stays above the slowest
    /// take on record for its size: 1,093 frames at 640 × 1152 took 3,985 seconds for 30 steps, or 0.165 seconds per
    /// frame, megapixel and step.
    static func renderLimit(frames: Int, canvas: ShotCanvas, steps: Int) -> TimeInterval {
        let megapixels = Double(canvas.width * canvas.height) / 1_000_000
        let slow = 120 + 0.2 * Double(frames) * megapixels * Double(steps)
        return min(longestRender, max(timeout, (slow / 60).rounded(.up) * 60))
    }

    private static func steps(_ controls: [String: JSONValue]) -> Int {
        let preset = controls["49.preset"]?.stringValue ?? NativeH3Speed.Preset.full.rawValue
        let recipe = try? ShotPlan.graph().choiceDefaults(at: .init(node: "49", input: "preset"), choice: preset)
        return controls["49.preset.steps"]?.intValue ?? recipe?["steps"]?.intValue ?? 30
    }

    static func renderLimit(for shot: Shot, plan: ShotPlan) -> TimeInterval {
        let canvas = (try? ShotFrame(shot: shot, plan: plan).resolution()) ?? shot.canvas
        return renderLimit(frames: shot.frameCount, canvas: canvas, steps: steps(plan.controls))
    }

    static func renderLimit(for request: TakeRequest) -> TimeInterval {
        guard let canvas = ShotFrame.resolution(for: request) else { return longestRender }
        return renderLimit(frames: request.expectedFrameCount, canvas: canvas, steps: steps(request.controls))
    }
}
