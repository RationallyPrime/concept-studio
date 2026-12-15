import Foundation
import PrevisCore

/// Moving an entity together with its blocking. Lives with the model, not the viewport, so the viewport handles,
/// the arrow-key nudge and the plate commands all build the same commands.
enum ShotsEntityMove {
    /// Moves entities with their blocking, as one batch for `ShotsStore.run(_:)` or `ShotsStore.preview`. Each
    /// entity's placement, and every mark and `via` waypoint of its track in the shot's take, turn by `turn.angle`
    /// (heading convention, about world Y) around `turn.pivot`, then shift by `delta`. A turn also turns the
    /// placement heading and each mark's `arriveHeading`. The arrow-key nudge only shifts; the D4 handle drag of an
    /// entity with marks shifts or turns about its drawn body (Blockout `SceneManager.ts:1250-1270`).
    static func commands(
        for ids: [EntityID],
        by delta: Vec3,
        turning turn: (pivot: Vec3, angle: Double)? = nil,
        in scene: PrevisScene,
        currentShot: Shot?
    ) -> [ShotsCommand] {
        let shot = currentShot ?? scene.shots.first
        let take = shot.flatMap { active in
            scene.blocking.first { $0.id == active.blockingTakeID }
        } ?? scene.blocking.first
        func moved(_ point: Vec3) -> Vec3 {
            var point = point
            if let turn {
                let c = cos(turn.angle)
                let s = sin(turn.angle)
                let dx = point.x - turn.pivot.x
                let dz = point.z - turn.pivot.z
                point = Vec3(turn.pivot.x + dx * c + dz * s, point.y, turn.pivot.z - dx * s + dz * c)
            }
            return Vec3(point.x + delta.x, point.y + delta.y, point.z + delta.z)
        }
        func turned(_ heading: Double) -> Double {
            guard let turn else { return heading }
            return normalizeAngle(heading + turn.angle)
        }
        var commands: [ShotsCommand] = []
        for id in ids {
            var placement = scene.entities.first(where: { $0.id == id })?.placement
                ?? Placement(position: .zero, heading: 0, scale: 1)
            placement.position = moved(placement.position)
            placement.heading = turned(placement.heading)
            commands.append(.setPlacement(id, placement))
            if let shotID = shot?.id,
               let track = take?.tracks.first(where: { $0.entityID == id }) {
                for var mark in track.marks {
                    mark.position = moved(mark.position)
                    mark.via = mark.via.map(moved)
                    mark.arriveHeading = mark.arriveHeading.map(turned)
                    commands.append(.updateActorMark(shotID, id, mark))
                }
            }
        }
        return commands
    }

    /// An angle wrapped into [-pi, pi).
    static func normalizeAngle(_ angle: Double) -> Double {
        var wrapped = (angle + .pi).truncatingRemainder(dividingBy: 2.0 * .pi)
        if wrapped < 0 {
            wrapped += 2.0 * .pi
        }
        return wrapped - .pi
    }
}
