import Foundation
import PrevisCore

/// Where the director set the camera's focus, read from the evaluated camera at the marks that place it.
enum CameraFocus {
    /// The points focus rests at or moves between. Empty when no camera mark sets a distance.
    static func read(_ frames: [SceneFrame], at marks: [Int]) -> [PromptFacts.Focus] {
        let points = Set(marks).filter(frames.indices.contains).sorted().map { index in
            let camera = frames[index].camera
            return PromptFacts.Focus(
                frame: index, distance: camera.focusDistance.map { ($0 * 100).rounded() / 100 },
                entityID: camera.focusDistance.flatMap { sharpest(at: $0, in: frames[index]) }
            )
        }
        guard points.contains(where: { $0.distance != nil }) else { return [] }
        // A point between two like it says nothing new, and neither does a last one like the point before it.
        return points.indices.filter { index in
            let before = index > 0 && same(points[index - 1], points[index])
            let after = index + 1 >= points.count || same(points[index], points[index + 1])
            return !(before && after)
        }.map { points[$0] }
    }

    private static func same(_ a: PromptFacts.Focus, _ b: PromptFacts.Focus) -> Bool {
        if let entity = a.entityID { return entity == b.entityID }
        guard b.entityID == nil else { return false }
        guard let from = a.distance, let to = b.distance else { return a.distance == b.distance }
        return abs(from - to) <= Threshold.sameFocus * max(from, to)
    }

    /// The entity in the picture whose middle is nearest the focus distance, or nil when nothing stands there.
    private static func sharpest(at distance: Double, in frame: SceneFrame) -> EntityID? {
        let size = frame.canvas.pixelSize
        let near = frame.entities.compactMap { entity -> (id: EntityID, gap: Double)? in
            let box = entity.bounds
            let middle = Vec3(
                (box.min.x + box.max.x) / 2, (box.min.y + box.max.y) / 2, (box.min.z + box.max.z) / 2
            )
            guard let rect = box.projectedRect(camera: frame.camera, size: size), rect.width > 0, rect.height > 0
            else { return nil }
            return (entity.id, abs(CameraLegs.length(CameraLegs.difference(middle, frame.camera.position)) - distance))
        }
        guard let best = near.min(by: { $0.gap < $1.gap }),
              best.gap <= max(Threshold.focusReach, Threshold.focusShare * distance) else { return nil }
        return best.id
    }
}
