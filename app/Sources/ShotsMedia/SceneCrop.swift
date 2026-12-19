import CoreGraphics
import Foundation

/// A reversible framing crop inside a placement's oriented source picture, using normalized 0...1 coordinates
/// from the upper-left corner. Omitted when uncropped so saved edits stay byte-identical.
public struct SceneCrop: Codable, Hashable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public var isValid: Bool {
        x.isFinite && y.isFinite && width.isFinite && height.isFinite
            && x >= 0 && y >= 0 && width > 0.05 && height > 0.05
            && x + width <= 1.0001 && y + height <= 1.0001
    }

    public var isIdentity: Bool {
        abs(x) < 1e-6 && abs(y) < 1e-6 && abs(width - 1) < 1e-6 && abs(height - 1) < 1e-6
    }

    /// A centered zoom-in crop at `zoom` (> 1.0), preserving aspect ratio.
    public static func centered(zoom: Double) -> SceneCrop {
        let clamped = max(1.0, zoom)
        let span = 1.0 / clamped
        let inset = (1.0 - span) / 2.0
        return SceneCrop(x: inset, y: inset, width: span, height: span)
    }

    public var zoomFactor: Double {
        guard width > 0, height > 0 else { return 1 }
        return 1.0 / max(width, height)
    }

    public var summary: String {
        let percent = Int((zoomFactor * 100).rounded())
        return "\(percent)% framing"
    }
}
