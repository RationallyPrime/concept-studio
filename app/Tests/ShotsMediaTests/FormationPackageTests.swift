import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
struct FormationPackageTests {
    @Test func exportedBoxesFollowTheLastOccupantThroughDeparture() async throws {
        var scene = ShotsSamples.twoPersonWalk(small: true).scenes[0]
        let formation = scene.entities[0].id, member = scene.entities[1].id
        scene.entities[0].formation = Formation(rows: 1, columns: 1, rowSpacing: 1, columnSpacing: 1)
        scene.entities[0].placement.position = .zero
        scene.entities[1].formationSlot = FormationSlot(formationID: formation, row: 1, column: 1)
        let shot = scene.shots[0]
        let departure = ActorMark(
            id: "departure", time: FrameGrid.time(ofFrame: 11), hold: 0, easeIn: 0, easeOut: 0,
            position: .zero, gait: .stand
        )
        scene.blocking[0].tracks = [Track(entityID: member, marks: [departure])]
        let parent = try scratchFolder()
        defer { try? FileManager.default.removeItem(at: parent) }
        let exporter = try ShotExporter(catalog: ContentCatalog.bundled())
        let package = try await exporter.export(
            scene: scene, shotID: shot.id, options: ExportOptions(passes: []), to: FolderDestination(parent: parent)
        ) { _ in }
        #expect(await PackageValidator.problems(at: package.url).isEmpty)
        let data = try Data(contentsOf: package.url.appendingPathComponent("shot.json"))
        let description = try JSONDecoder().decode(PackagedScene.self, from: data)
        #expect(description.scene == scene)
        let groupSubject = try #require(description.subjects.first { $0.entityID == formation })
        let namedSubject = try #require(description.subjects.first { $0.entityID == member })
        #expect(groupSubject.boxes.map(\.frame) == [0])
        #expect(namedSubject.boxes.map(\.frame) == [0, 11, shot.frameCount - 1])
    }
}

private struct PackagedScene: Decodable {
    struct Subject: Decodable {
        let entityID: EntityID
        let boxes: [Box]
    }

    struct Box: Decodable {
        let frame: Int
    }

    let scene: PrevisScene
    let subjects: [Subject]
}
