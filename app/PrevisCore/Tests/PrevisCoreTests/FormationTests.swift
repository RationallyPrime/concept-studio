import Foundation
@testable import PrevisCore
import Testing

struct FormationTests {
    @Test func oneTrackMovesTheGridAndTheNamedMemberLeavesAtItsOwnMark() throws {
        let catalog = try ContentCatalog.bundled()
        let scene = sceneWithFormation()
        let copy = try JSONDecoder().decode(PrevisScene.self, from: JSONEncoder().encode(scene))
        #expect(copy == scene)
        #expect(ShotsValidation.problems(in: ShotsDocument(version: 1, scenes: [copy]), catalog: catalog).isEmpty)
        let evaluator = try ShotEvaluator(scene: copy, shotID: "shot", catalog: catalog)
        let before = evaluator.frame(12)
        let group = try #require(before.entities.first)
        let named = try #require(before.entities.last)
        #expect(group.id == "squad")
        #expect(group.position == Vec3(0, 0, -1))
        #expect(group.formationPoses.count == 1)
        #expect(group.formationPoses[0].keypoints.count == 18)
        #expect(Set(group.parts.map(\.id)).count == group.parts.count)
        #expect(named.position == Vec3(1, 0, -1))
        #expect(named.formationID == "squad")
        #expect(named.gait == group.gait)
        #expect(group.bounds.max.x == named.bounds.max.x)

        let onDeparture = evaluator.frame(24)
        #expect(onDeparture.entities.last?.position == Vec3(1, 0, -2))
        #expect(onDeparture.entities.last?.formationID == nil)
        let after = evaluator.frame(36)
        #expect(after.entities.last?.position.x == 2)
        #expect(after.entities.first?.formationPoses.count == 1)
        #expect(try #require(after.entities.first?.bounds.max.x) < 0)
        #expect(evaluator.frame(12) == before)
    }

    @Test func invalidGeometryAndOccupiedSlotsAreRejectedBeforeEvaluation() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = sceneWithFormation()
        scene.entities[0].formation?.rows = Int.max
        #expect(throws: ShotsError.self) { try ShotEvaluator(scene: scene, shotID: "shot", catalog: catalog) }
        scene = sceneWithFormation()
        var other = scene.entities[1]
        other.id = "other"
        scene.entities.append(other)
        #expect(throws: ShotsError.self) { try ShotEvaluator(scene: scene, shotID: "shot", catalog: catalog) }
    }

    @Test func aPlateBriefCanPlaceANamedMemberOnlyAfterDepartureAtFrameZero() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = ShotsSamples.plateStaging().scenes[0]
        let squad = sceneWithFormation()
        scene.entities += squad.entities
        scene.blocking[0].tracks = [Track(entityID: "cadet", marks: [mark("leave", time: 0.5, position: .zero)])]
        let brief = BlockingBrief(shot: scene.shots[0].name, characters: [
            .init(name: "Cadet", frameX: 0.3, relation: .behind, piece: "Long table"),
        ])
        let before = scene
        #expect(throws: ShotsError.self) { try BlockingSolver.apply(brief, to: &scene, catalog: catalog) }
        #expect(scene == before)
        scene.blocking[0].tracks[0].marks[0].time = 0
        let result = try BlockingSolver.apply(brief, to: &scene, catalog: catalog)
        let frame = try ShotEvaluator(scene: scene, shotID: result.shotID, catalog: catalog).frame(0)
        let member = try #require(frame.entities.first { $0.id == "cadet" })
        #expect(member.formationID == nil)
        #expect(abs(member.position.z + 4.925) < 1e-6)
    }

    @Test func aPlateBriefPlacesAFormationNearerForATighterShot() throws {
        let catalog = try ContentCatalog.bundled()
        func placed(_ show: BodyExtent) throws -> (distance: Double, staged: StagedCharacter) {
            var scene = ShotsSamples.plateStaging().scenes[0]
            var squad = sceneWithFormation().entities[0]
            squad.formation?.columns = 1
            scene.entities.append(squad)
            let brief = BlockingBrief(shot: scene.shots[0].name, characters: [.init(name: "Squad", show: show)])
            let result = try BlockingSolver.apply(brief, to: &scene, catalog: catalog)
            let frame = try ShotEvaluator(scene: scene, shotID: result.shotID, catalog: catalog).frame(0)
            let staged = try #require(StagingAnalysis.characters(in: frame).first { $0.entityID == "squad" })
            return (staged.distance, staged)
        }
        let full = try placed(.headToBoots), close = try placed(.waistUp)
        #expect(full.staged.lowest == .feet)
        #expect(close.staged.lowest == BodyExtent.waistUp.lowest)
        #expect(close.distance < full.distance)
    }

    @Test func aShotThatAsksForAFormationWarnsWhenItIsOutOfFrame() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = sceneWithFormation()
        scene.blocking[0].tracks = []
        scene.shots[0].camera.marks[0].position = Vec3(0, 1, 10)
        scene.shots[0].camera.marks[0].focalLength = 24
        scene.shots[0].asks = [FramingAsk(entityID: "squad", extent: .headToBoots)]
        func warnings() throws -> [String] {
            try ShotEvaluator(scene: scene, shotID: "shot", catalog: catalog).stagingWarnings().map(\.message)
        }
        #expect(try !warnings().contains { $0.contains("doesn't show Squad") })
        scene.entities[0].placement.position = Vec3(60, 0, 0)
        scene.entities.removeAll { $0.id == "cadet" }
        #expect(try warnings().contains { $0.contains("doesn't show Squad") && $0.contains("the formation") })
    }

    @Test func layoutUsesVisibleOccupantsOnEitherSideOfAnEmptyAisle() throws {
        let catalog = try ContentCatalog.bundled()
        var scene = sceneWithFormation()
        scene.blocking[0].tracks = []
        scene.entities[0].formation?.columnSpacing = 4
        scene.shots[0].canvas = ShotCanvas(width: 640, height: 640)
        scene.shots[0].camera.marks[0].position = Vec3(0, 1, 10)
        scene.shots[0].camera.marks[0].focalLength = 24
        for (id, x) in [("left", -1.6), ("right", 1.6)] {
            let wall = SetPiece(kind: .wall, size: Vec3(1.25, 3, 0.2), steps: 0, inPlate: true)
            scene.entities.append(PrevisEntity(
                id: id, assetID: wall.assetID, name: id,
                placement: Placement(position: Vec3(x, 0, 2), heading: 0, scale: 1), setPiece: wall
            ))
        }
        func staged() throws -> [StagedCharacter] {
            let frame = try ShotEvaluator(scene: scene, shotID: "shot", catalog: catalog).frame(0)
            return StagingAnalysis.characters(in: frame)
        }
        let hidden = try staged()
        #expect(hidden.map(\.isVisible) == [false, false])
        #expect(hidden[0].box == nil)
        #expect(hidden[0].cut == .hidden(by: ["left", "right"]))

        scene.entities.removeAll { $0.id == "right" }
        let revealed = try staged()
        #expect(revealed.map(\.isVisible) == [true, true])
        let groupBox = try #require(revealed[0].box)
        #expect(groupBox.x > 0.5)
        #expect(revealed[0].visibleFraction == 0.5)

        scene.blocking[0].tracks = [Track(entityID: "cadet", marks: [mark("exit", time: 0, position: Vec3(2, 0, 0))])]
        let departed = try staged()
        #expect(departed.map(\.isVisible) == [false, true])
        #expect(departed[0].box == nil)
    }

    private func sceneWithFormation() -> PrevisScene {
        var scene = PrevisScene.make(
            id: "scene",
            name: "Courtyard",
            takeID: "take",
            shotID: "shot",
            cameraMarkID: "cam"
        )
        let placement = Placement(position: .zero, heading: 0, scale: 1)
        scene.entities = [
            PrevisEntity(
                id: "squad", assetID: "person.man", name: "Squad", placement: placement,
                formation: Formation(rows: 1, columns: 2, rowSpacing: 1, columnSpacing: 2)
            ),
            PrevisEntity(
                id: "cadet", assetID: "person.woman", name: "Cadet", placement: placement,
                formationSlot: FormationSlot(formationID: "squad", row: 1, column: 2)
            ),
        ]
        scene.blocking[0].tracks = [
            Track(entityID: "squad", marks: [
                mark("s1", time: 0, position: .zero), mark("s2", time: 1, position: Vec3(0, 0, -2)),
            ]),
            Track(entityID: "cadet", marks: [
                mark("c1", time: 1, position: Vec3(1, 0, -2)), mark("c2", time: 2, position: Vec3(3, 0, -2)),
            ]),
        ]
        return scene
    }

    private func mark(_ id: String, time: Double, position: Vec3) -> ActorMark {
        ActorMark(
            id: id, time: time, hold: 0, easeIn: 0, easeOut: 0, position: position, gait: .walk, arriveHeading: 0
        )
    }
}
