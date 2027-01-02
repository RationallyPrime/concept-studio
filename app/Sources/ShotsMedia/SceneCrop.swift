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

    public var zoomFactor: Double {
        guard width > 0, height > 0 else { return 1 }
        return 1.0 / max(width, height)
    }

    public var summary: String {
        let percent = Int((zoomFactor * 100).rounded())
        return "\(percent)% framing"
    }
}
