@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// A shot arrives in Edit with the order and length it was given in Blockout, and Edit's own changes stay.
@MainActor
@Suite("Blockout order and trims in Edit")
struct BlockoutOrderInEditTests {
    @Test func aShortenedShotMovedEarlierKeepsBothThroughReopenUndoAndAnUnrelatedEdit() async throws {
        let folder = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: folder) }
        var project = try ProductionProject.create(at: folder)
        let created = try project.createScene(named: "Kitchen")
        func openStore() throws -> ShotsStore {
            let url = project.shotsURL(for: created.id)
            let document = try JSONDecoder().decode(ShotsDocument.self, from: Data(contentsOf: url))
            return try ShotsStore(catalog: .bundled(), document: document, saveURL: url)
        }
        let store = try openStore()
        let first = try #require(store.currentShot)
        let second = try store.copyShot(first.id)
        let half = first.frameCount / 2
        try store.perform(.setEditFrameCount(second, half))
        try store.perform(.moveShot(second, by: -1))
        try store.perform(.renameShot(first.id, name: "Doorway"))
        store.undo()
        store.redo()
        try store.flush()

        try project.addToScene(shotID: first.id, sceneID: created.id)
        try project.addToScene(shotID: second, sceneID: created.id)
        let reopened = try ProductionProject.open(at: folder)
        var edit = try reopened.edit(for: created.id)
        #expect(edit.placements.map(\.shotID) == [second, first.id])
        #expect(edit.placements.map(\.outFrameExclusive) == [half, nil])
        let cut = try await reopened.resolveCut(scene: #require(openStore().currentScene), edit: edit)
        #expect(cut.duration == TakeReviewTiming.shotTime(half + first.frameCount))

        // Edit's own trim, repeat and order win over anything Blockout does afterwards.
        let placed = edit.placements[0].placementID
        let original = edit
        try edit.trim(placed, first: 2, last: 5, frameCount: first.frameCount)
        _ = edit.repeatPlacement(placed)
        edit.move(placed, to: 2)
        try reopened.saveEdit(edit, replacing: original, for: created.id)
        for _ in 0 ..< 3 {
            store.undo()
        }
        try store.flush()
        #expect(try openStore().currentScene?.shots.map(\.editFrameCount) == [nil, nil])
        #expect(try ProductionProject.open(at: folder).edit(for: created.id) == edit)
    }

    @Test func aShotGoesAfterTheEarlierOnesWhateverEditRearranged() throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        let plan = try #require(scene.shots.first)
        scene.shots = ["a", "b", "c"].map { id in
            var shot = plan
            shot.id = id
            shot.editFrameCount = id == "b" ? 5 : nil
            return shot
        }
        // Edit opens on the last shot and returns to it.
        var edit = SceneEdit()
        for id in ["c", "a", "c"] {
            edit.append(shotID: id)
        }
        let added = edit.place("b", in: scene, media: nil)
        #expect(edit.placements.map(\.shotID) == ["c", "a", "b", "c"])
        #expect(edit.placements[2].placementID == added && edit.placements[2].outFrameExclusive == 5)
        // Adding it again is a new use of the whole shot, at the end.
        _ = edit.place("b", in: scene, media: nil)
        #expect(edit.placements.map(\.shotID) == ["c", "a", "b", "c", "b"])
        #expect(edit.placements.map(\.outFrameExclusive) == [nil, nil, 5, nil, nil])
    }

    @Test(arguments: [(24, 22, 12), (48, 44, 24), (24, 9, nil)])
    func theTrimLandsAtTheSameMomentInTheChosenTake(fps: Int, frames: Int, expected: Int?) throws {
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].editFrameCount = 12
        let media = TakeMedia(
            startSeconds: 0.1, frameCount: frames, frameRateNumerator: fps, frameRateDenominator: 1,
            durationSeconds: Double(frames) / Double(fps),
            // Rounded to milliseconds, as a coarse movie timescale does.
            presentationTimes: (0 ..< frames).map { 0.1 + (Double($0) / Double(fps) * 1000).rounded() / 1000 },
            width: 320, height: 576, audioTracks: 0
        )
        var edit = SceneEdit()
        _ = edit.place(scene.shots[0].id, in: scene, media: media)
        #expect(edit.placements.map(\.outFrameExclusive) == [expected])
    }
}
