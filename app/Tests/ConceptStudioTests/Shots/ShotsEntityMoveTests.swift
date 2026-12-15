@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

/// Moving an entity with its blocking: the commands, not the viewport, carry the contract. Expected numbers are
/// worked by hand from the marks set up below.
@Suite("Moving an entity with its blocking")
struct ShotsEntityMoveTests {
    private let man: EntityID = "ent_000000000001"

    /// The sample walk with the Man's marks replaced by known ones, so every expectation is hand-computable.
    private func scene() throws -> PrevisScene {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let manIndex = try #require(scene.blocking[0].tracks.firstIndex { $0.entityID == man })
        scene.blocking[0].tracks[manIndex].marks = [
            ActorMark(
                id: "mark_00000000000a", time: 0, hold: 0, easeIn: 0, easeOut: 0,
                position: Vec3(1, 0, 2), gait: .walk, arriveHeading: 0.5
            ),
            ActorMark(
                id: "mark_00000000000b", time: 1.5, hold: 0.25, easeIn: 0.1, easeOut: 0.2,
                position: Vec3(3, 0, 4), via: [Vec3(2, 0, 1)], gait: .walk
            ),
        ]
        let entityIndex = try #require(scene.entities.firstIndex { $0.id == man })
        scene.entities[entityIndex].placement = Placement(position: Vec3(-1, 0, 0), heading: 0.2, scale: 1)
        return scene
    }

    private func close(_ a: Vec3, _ b: Vec3) -> Bool {
        abs(a.x - b.x) < 1e-9 && abs(a.y - b.y) < 1e-9 && abs(a.z - b.z) < 1e-9
    }

    /// The placement and the two marks the commands write for the Man, in order.
    private func written(_ commands: [ShotsCommand]) throws -> (placement: Placement, marks: [ActorMark]) {
        guard case let .setPlacement(id, placement) = try #require(commands.first), id == man else {
            Issue.record("the first command is not the Man's placement")
            throw CancellationError()
        }
        let marks = commands.dropFirst().compactMap { command -> ActorMark? in
            if case let .updateActorMark(_, id, mark) = command, id == man { return mark }
            return nil
        }
        return (placement, marks)
    }

    @Test
    func aShiftMovesThePlacementAndEveryMarkAndWaypointByTheSameDelta() throws {
        let scene = try scene()
        let commands = ShotsEntityMove.commands(
            for: [man], by: Vec3(1, 0.5, -2), in: scene, currentShot: scene.shots[0]
        )

        #expect(commands.count == 3)
        let (placement, marks) = try written(commands)
        #expect(placement.position == Vec3(0, 0.5, -2))
        #expect(placement.heading == 0.2)
        #expect(marks.map(\.id) == ["mark_00000000000a", "mark_00000000000b"])
        #expect(marks.map(\.position) == [Vec3(2, 0.5, 0), Vec3(4, 0.5, 2)])
        #expect(marks[1].via == [Vec3(3, 0.5, -1)])
        #expect(marks.map(\.arriveHeading) == [0.5, nil])
        // Timing is the mark's own and is not touched.
        #expect(marks.map(\.time) == [0, 1.5])
        #expect(marks.map(\.hold) == [0, 0.25])
        #expect(marks.map(\.easeIn) == [0, 0.1])
        #expect(marks.map(\.easeOut) == [0, 0.2])
    }

    @Test
    func aTurnSwingsEverythingAboutThePivotAndTurnsTheHeadings() throws {
        let scene = try scene()
        let commands = ShotsEntityMove.commands(
            for: [man], by: .zero, turning: (pivot: Vec3(1, 0, 2), angle: .pi / 2),
            in: scene, currentShot: scene.shots[0]
        )

        // A quarter turn about (1, 0, 2) sends (px, py, pz) to (1 + (pz - 2), py, 2 - (px - 1)).
        let (placement, marks) = try written(commands)
        #expect(close(placement.position, Vec3(-1, 0, 4)))
        #expect(abs(placement.heading - (0.2 + .pi / 2)) < 1e-9)
        #expect(close(marks[0].position, Vec3(1, 0, 2)))
        #expect(close(marks[1].position, Vec3(3, 0, 0)))
        #expect(close(marks[1].via[0], Vec3(0, 0, 1)))
        let firstHeading = try #require(marks[0].arriveHeading)
        #expect(abs(firstHeading - (0.5 + .pi / 2)) < 1e-9)
        #expect(marks[1].arriveHeading == nil)
        #expect(marks.map(\.time) == [0, 1.5])
    }

    @Test
    func anotherActorIsLeftAloneAndAnEntityWithoutMarksMovesOnlyItsPlacement() throws {
        let scene = try scene()
        let chair: EntityID = "ent_000000000003"
        let chairStart = try #require(scene.entities.first { $0.id == chair }?.placement)
        #expect(scene.blocking[0].tracks.first { $0.entityID == chair } == nil)

        let commands = ShotsEntityMove.commands(for: [chair], by: Vec3(2, 0, 0), in: scene, currentShot: scene.shots[0])

        #expect(commands == [.setPlacement(chair, Placement(
            position: Vec3(chairStart.position.x + 2, chairStart.position.y, chairStart.position.z),
            heading: chairStart.heading,
            scale: chairStart.scale
        ))])
    }

    /// Every command a move writes is about one of `ids`: moving the Man must not walk the Woman's track.
    private func subjects(_ commands: [ShotsCommand]) -> [EntityID] {
        commands.compactMap { command in
            switch command {
            case let .setPlacement(id, _): id
            case let .updateActorMark(_, id, _): id
            default: nil
            }
        }
    }

    @Test
    func anActorWithMarksIsLeftAloneWhenAnotherActorShiftsOrTurns() throws {
        let scene = try scene()
        let woman: EntityID = "ent_000000000002"
        #expect(try #require(scene.blocking[0].tracks.first { $0.entityID == woman }).marks.isEmpty == false)

        let shifted = ShotsEntityMove.commands(for: [man], by: Vec3(1, 0, 0), in: scene, currentShot: scene.shots[0])
        let turned = ShotsEntityMove.commands(
            for: [man], by: .zero, turning: (pivot: Vec3(1, 0, 2), angle: .pi / 2),
            in: scene, currentShot: scene.shots[0]
        )

        #expect(shifted.count == 3)
        #expect(turned.count == 3)
        #expect(Set(subjects(shifted)) == [man])
        #expect(Set(subjects(turned)) == [man])
    }

    @Test
    func severalEntitiesWritePlacementThenMarksForEachIdInInputOrder() throws {
        let scene = try scene()
        let woman: EntityID = "ent_000000000002"
        let womanMarks = try #require(scene.blocking[0].tracks.first { $0.entityID == woman }).marks.count

        for ids in [[man, woman], [woman, man]] {
            let commands = ShotsEntityMove.commands(for: ids, by: Vec3(1, 0, 0), in: scene, currentShot: scene.shots[0])
            let expected = ids.flatMap { id in Array(repeating: id, count: 1 + (id == man ? 2 : womanMarks)) }
            #expect(subjects(commands) == expected)
            for id in ids {
                let first = try #require(commands.first { subjects([$0]) == [id] })
                guard case .setPlacement = first else {
                    Issue.record("the first command for \(id) is not its placement")
                    continue
                }
            }
        }
    }
}
