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
        self == .h3 ? Int.max - step : 257
    }

    public func isValid(_ frames: Int) -> Bool {
        if self == .h3 { return FrameGrid.isValid(frames) }
        return frames >= minFrames && (frames - 1).isMultiple(of: step)
    }

    /// Keep an overlength shot editable when switching models. Render validation requires
    /// shortening it explicitly, so selecting LTX never discards an entire long take.
    public func snap(_ frames: Int) -> Int {
        if self == .h3 { return FrameGrid.snap(frames) }
        let safe = min(max(frames, minFrames), Int.max - step)
        return 1 + (safe - 1 + step / 2) / step * step
    }
}
