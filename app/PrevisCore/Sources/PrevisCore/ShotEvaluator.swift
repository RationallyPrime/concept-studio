// Translated from Blockout (https://github.com/wassermanproductions/blockout) src/engine/evaluate.ts at 3f2d0564,
// Apache-2.0, by Sam Wasserman (wassermanproductions.com). Changes: contract types, immutable plans built once in
// the initialiser, attachments and boardings resolved as one graph, authored turns that finish on arrival, vertical
// moves that keep their heading, one easing for the camera's position and orientation. See Resources/NOTICE.

import Foundation

// CONTRACTS section 5.4. Legs, paths, easing, holds and joint blending; boarding and attachments as one
// dependency-ordered graph; the camera with lens, aim lock, mount and rig noise.

public struct ShotEvaluator: Sendable {
    let sceneID: SceneID
    let shot: Shot
    let rehearsalDuration: Double
    let plate: LocationPlate?
    let surfaces: SetSurfaces
    let entities: [Resolved]
    let tracks: [EntityID: ActorPlan]
    private let graph: AttachmentGraph
    let camera: TrackPlan

    struct Resolved: Sendable {
        var entity: PrevisEntity
        var asset: AssetSpec
        var height: Double {
            asset.height * entity.placement.scale
        }
    }

    public init(scene: PrevisScene, shotID: ShotID, catalog: ContentCatalog) throws {
        guard let shot = scene.shots.first(where: { $0.id == shotID }) else {
            throw ShotsError.invalid([
                ShotsProblem(
                    severity: .error,
                    message: "Scene \"\(scene.name)\" has no shot with id \(shotID); pick one of its shots.",
                    sceneID: scene.id,
                    shotID: shotID
                ),
            ])
        }
        let resolved = try Self.resolve(scene, shot: shot, catalog: catalog)
        let plans = Self.plans(scene, shot: shot, resolved: resolved)

        graph = Self.graph(resolved, plans)
        sceneID = scene.id
        self.shot = shot
        rehearsalDuration = scene.shots.lazy.filter { $0.blockingTakeID == shot.blockingTakeID }
            .map(\.duration).max() ?? shot.duration
        plate = shot.plateID.flatMap { id in scene.plates.first { $0.id == id } }
        surfaces = SetSurfaces(entities: scene.entities)
        entities = resolved
        tracks = plans
        camera = TrackPlan(waypoints: shot.camera.marks.map(Waypoint.init))
    }

    /// Every entity with its asset, or an error naming each unknown asset and each attachment cycle.
    private static func resolve(
        _ scene: PrevisScene,
        shot: Shot,
        catalog: ContentCatalog
    ) throws -> [Resolved] {
        var problems = scene.formationProblems(catalog: catalog)
        var resolved: [Resolved] = []
        for entity in scene.entities {
            if let asset = catalog.asset(entity.assetID) {
                resolved.append(Resolved(entity: entity, asset: asset))
            } else {
                problems.append(
                    ShotsProblem(
                        severity: .error,
                        message: "\"\(entity.name)\" uses the unknown asset \(entity.assetID); "
                            + "choose an asset from the catalog.",
                        sceneID: scene.id,
                        shotID: shot.id,
                        entityID: entity.id
                    )
                )
            }
        }
        if !problems.isEmpty { throw ShotsError.invalid(problems) }
        let cycles = AttachmentCycles.find(in: scene.entities)
        if !cycles.isEmpty {
            throw ShotsError.invalid(cycles.map { cycle in
                let names = cycle.map { id in "\"\(scene.entities.first { $0.id == id }?.name ?? id)\"" }
                return ShotsProblem(
                    severity: .error,
                    message: "\(names.joined(separator: " and ")) are attached to each other in a cycle; "
                        + "detach one of them.",
                    sceneID: scene.id,
                    shotID: shot.id,
                    entityID: cycle[0]
                )
            })
        }
        return resolved
    }

    private static func plans(
        _ scene: PrevisScene,
        shot: Shot,
        resolved: [Resolved]
    ) -> [EntityID: ActorPlan] {
        let take = scene.blocking.first { $0.id == shot.blockingTakeID } ?? scene.blocking.first
        var plans: [EntityID: ActorPlan] = [:]
        for track in take?.tracks ?? [] where !track.marks.isEmpty {
            guard let entity = resolved.first(where: { $0.entity.id == track.entityID })?.entity else { continue }
            plans[track.entityID] = ActorPlan(
                marks: track.marks,
                placementHeading: entity.placement.heading
            )
        }
        return plans
    }

    private static func graph(_ resolved: [Resolved], _ plans: [EntityID: ActorPlan]) -> AttachmentGraph {
        var graph = AttachmentGraph(resolved: resolved, tracks: plans)
        graph.capture { time in
            resolved.map { item in
                let placement = item.entity.placement
                return plans[item.entity.id]?.pose(at: time, fallbackHeading: placement.heading)
                    ?? EntityPose(position: placement.position, heading: placement.heading)
            }
        }
        return graph
    }

    public var frameCount: Int {
        shot.frameCount
    }

    public func frame(_ index: Int) -> SceneFrame {
        let clamped = min(max(index, 0), max(shot.frameCount - 1, 0))
        return sceneFrame(index: clamped, time: FrameGrid.time(ofFrame: clamped))
    }

    public func frame(at time: Double) -> SceneFrame {
        sceneFrame(index: nil, time: min(max(time.isFinite ? time : 0, 0), shot.duration))
    }

    /// Things the shot allows but the user should look at: a leg faster or slower than its gait, the camera crossing
    /// the
    /// line between two people, a frame count outside the trained range, marks past the end of the shot, and the two
    /// Blockout behaviours that are kept (marks at the same time teleport; a pan turns the short way round).
    public func warnings() -> [ShotsProblem] {
        computeWarnings()
    }

    /// Each moving entity's path with its marks, then the camera's.
    public func paths() -> [MotionPath] {
        var out: [MotionPath] = []
        for resolved in entities {
            guard let plan = tracks[resolved.entity.id] else { continue }
            out.append(plan.track.motionPath(subject: .entity(resolved.entity.id)))
        }
        if !shot.camera.marks.isEmpty { out.append(camera.motionPath(subject: .camera)) }
        return out
    }

    // MARK: Frames

    private func sceneFrame(index: Int?, time: Double) -> SceneFrame {
        var poses = entities.map { pose(of: $0, at: time) }
        // Nobody sinks into a dais or a flight of steps: a person or animal over one stands on its top. This comes
        // before attachments are resolved, so whoever rides or is carried follows a parent the dais has raised.
        if !surfaces.isEmpty {
            for index in poses.indices where entities[index].asset.rig != .none {
                let position = poses[index].position
                poses[index].position.y = max(position.y, surfaces.floor(x: position.x, z: position.z))
            }
        }
        graph.resolve(&poses, at: time)
        for index in poses.indices {
            poses[index].time = time
        }
        var frames = zip(entities, poses).map { item, pose -> EntityFrame? in
            guard item.entity.formation == nil else { return nil }
            return EntityFrame.posed(item.entity, asset: item.asset, state: pose)
        }
        let named = Dictionary(uniqueKeysWithValues: entities.indices.compactMap { index in
            if let slot = entities[index].entity.formationSlot, let frame = frames[index] {
                return (slot, frame)
            }
            return nil
        } as [(FormationSlot, EntityFrame)])
        for index in entities.indices {
            let item = entities[index]
            guard let formation = item.entity.formation else { continue }
            frames[index] = EntityFrame.formed(
                item.entity, asset: item.asset, layout: formation, state: poses[index], named: named
            )
        }
        return SceneFrame(
            index: index,
            time: time,
            canvas: shot.canvas,
            camera: cameraFrame(at: time, poses: poses),
            entities: frames.compactMap(\.self),
            plate: plate
        )
    }

    private func pose(of resolved: Resolved, at time: Double) -> EntityPose {
        let placement = resolved.entity.placement
        guard let plan = tracks[resolved.entity.id] else {
            return EntityPose(position: placement.position, heading: placement.heading)
        }
        return plan.pose(at: time, fallbackHeading: placement.heading)
    }

    // MARK: Camera

    private func cameraFrame(at time: Double, poses: [EntityPose]) -> CameraFrame {
        let setup = shot.camera
        let marks = setup.marks
        var position: Vec3, pan: Double, tilt: Double, roll: Double, focal: Double, focus: Double?
        let sorted = camera.sortedMarks(of: marks)
        switch marks.count {
        case 0:
            (position, pan, tilt, roll, focal, focus) = (Vec3(5, 1.6, 5), headingOf(dx: -5, dz: -5), 0, 0, 35, nil)
        case 1:
            let m = marks[0]
            (position, pan, tilt, roll, focal, focus) = (
                m.position,
                m.pan,
                m.tilt,
                m.roll,
                m.focalLength,
                m.focusDistance
            )
        default:
            let s = camera.sample(at: time)
            position = s.position
            if let legIndex = s.leg {
                let leg = camera.legs[legIndex]
                let from = sorted[leg.from], to = sorted[leg.to]
                // One easing for position, orientation and lens; Blockout eases the last two again with a smoothstep.
                let u = easedProgress(s.legProgress, easeOut: from.easeOut, easeIn: to.easeIn)
                pan = lerpAngle(from.pan, to.pan, u)
                tilt = lerpAngle(from.tilt, to.tilt, u)
                roll = lerpAngle(from.roll, to.roll, u)
                focal = lerp(from.focalLength, to.focalLength, u)
                focus = (from.focusDistance != nil && to.focusDistance != nil)
                    ? lerp(from.focusDistance ?? 0, to.focusDistance ?? 0, u)
                    : (to.focusDistance ?? from.focusDistance)
            } else {
                let m = sorted[s.atMark ?? 0]
                (pan, tilt, roll, focal, focus) = (m.pan, m.tilt, m.roll, m.focalLength, m.focusDistance)
            }
        }

        if setup.rig == .carMount, let id = setup.mountID,
           let mount = entities.firstIndex(where: { $0.entity.id == id }) {
            let m = poses[mount]
            position = Offset(x: position.x, y: position.y, z: position.z, rotY: 0)
                .apply(toParent: m.position, heading: m.heading)
            pan += m.heading
        }

        let aimed = setup.trackIDs.compactMap { id in entities.firstIndex { $0.entity.id == id } }
        if !aimed.isEmpty {
            let count = Double(aimed.count)
            let mean = aimed.reduce(Vec3.zero) { $0 + poses[$1].position } * (1 / count)
            let height = aimed.map { entities[$0].height }.max() ?? 0
            let dx = mean.x - position.x, dy = mean.y + height * 0.8 - position.y, dz = mean.z - position.z
            let flat = hypot(dx, dz)
            if flat > 1e-4 || abs(dy) > 1e-4 {
                pan = headingOf(dx: dx, dz: dz)
                tilt = atan2(dy, max(flat, 1e-4))
                if focus != nil { focus = max(0.3, (dx * dx + dy * dy + dz * dz).squareRoot()) }
            }
        }

        let noise = setup.rig.noise(seed: setup.seed, t: time, intensity: setup.rigIntensity)
        return CameraFrame.make(
            position: position + noise.position,
            pan: pan + noise.pan,
            tilt: tilt + noise.tilt,
            roll: roll + noise.roll,
            focalLength: focal,
            sensor: setup.sensor,
            aspect: shot.canvas.aspect
        ).focused(at: focus)
    }
}
