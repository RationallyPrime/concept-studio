/// Rendering uses one 24 fps editorial clock. Each model has a separate valid frame grid.
public enum ShotRenderModel: String, Codable, Sendable, CaseIterable {
    case h3 = "minimax-h3"
    case ltx25 = "ltx-2.5"

    public var title: String {
        self == .h3 ? "MiniMax H3" : "LTX-2.5"
    }

    public var step: Int {
        self == .h3 ? FrameGrid.step : 8
    }

    public var minFrames: Int {
        self == .h3 ? FrameGrid.base : 9
    }

    public var maxFrames: Int {
        if self == .h3 { return Int.max - step }
        // The pinned ComfyUI LTXVEmptyLatentAudio node accepts at most 1,000 frames.
        let audioLimit = 1000
        return (audioLimit - 1) / step * step + 1
    }

    public var maximumShotSeconds: Double {
        self == .h3 ? 60 : Double(maxFrames - 1) / Double(FrameGrid.fps)
    }

    public func isValid(_ frames: Int) -> Bool {
        if self == .h3 { return FrameGrid.isValid(frames) }
        return frames >= minFrames && (frames - 1).isMultiple(of: step)
    }

    /// Snap to the model grid without truncating an overlength shot during a switch.
    public func snap(_ frames: Int) -> Int {
        if self == .h3 { return FrameGrid.snap(frames) }
        let safe = min(max(frames, minFrames), Int.max - step)
        return 1 + (safe - 1 + step / 2) / step * step
    }
}
