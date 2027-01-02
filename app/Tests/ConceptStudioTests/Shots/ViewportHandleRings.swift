@testable import ConceptStudio
import Foundation
import PrevisCore

/// Points on the drawn handles, so a test can press on them.
extension ViewportHandleGizmoGeometry {
    func ringPointWorld(angle: Double) -> Vec3 {
        Vec3(pivot.x - worldRadius * sin(angle), pivot.y, pivot.z - worldRadius * cos(angle))
    }

    func tiltArcPointWorld(tiltAngle: Double) -> Vec3 {
        Vec3(
            pivot.x - worldRadius * cos(tiltAngle) * sin(heading),
            pivot.y + worldRadius * sin(tiltAngle),
            pivot.z - worldRadius * cos(tiltAngle) * cos(heading)
        )
    }

    func projectedScreenRadius(camera: EditorCamera, size: PixelSize) -> Double? {
        guard let center = camera.project(pivot, size: size) else { return nil }
        let view = camera.cameraFrame(for: size).viewMatrix()
        let right = Vec3(view.m[0], view.m[4], view.m[8])
        let rim = Vec3(
            pivot.x + right.x * worldRadius, pivot.y + right.y * worldRadius, pivot.z + right.z * worldRadius
        )
        guard let edge = camera.project(rim, size: size) else { return nil }
        return hypot(edge.x - center.x, edge.y - center.y)
    }
}
