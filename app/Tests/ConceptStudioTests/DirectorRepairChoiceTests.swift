import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// A repair accepted from a note, then the pause the same note asked for.
extension DirectorNoteTests {
    /// The repaired movie plays the same frames but is another file, so a stale digest cannot pass for it.
    private func deliverRepair(
        of take: TakeRecord, in f: Fixture, next: String?, later: String? = nil
    ) async throws -> TakeRecord {
        let frozen = try await f.project.freezeRepair(
            parentID: take.id, sceneID: f.scene.id, shotID: take.shotID, operation: .region, frames: 6 ..< 8,
            change: "Relax the left hand.",
            region: .init(sourceWidth: 64, sourceHeight: 32, x: 32, y: 8, width: 16, height: 8), next: next
        )
        var child = try await ProductionMovieFixture.deliver(
            in: f.project, sceneID: f.scene.id, shotID: take.shotID, frames: 9, dialogue: true
        )
        child.parentTakeID = take.id
        child.repair = frozen.repair
        child.repair?.later = later
        let index = try #require(child.outputs.firstIndex { $0.media != nil })
        let movie = f.project.directory.appendingPathComponent(child.outputs[index].relativePath)
        try (Data(contentsOf: movie) + Data([0, 0, 0, 8]) + Data("free".utf8)).write(to: movie)
        var receipt = try JSONValue(parsing: JSONEncoder().encode(child.outputs[index])).objectValue ?? [:]
        receipt["digest"] = try .string(RunArtifacts.sha256(of: movie))
        child.outputs[index] = try JSONDecoder().decode(
            TakeOutput.self, from: JSONValue.object(receipt).pythonDumpsData()
        )
        try f.project.saveTake(child, sceneID: f.scene.id)
        return child
    }

    @Test func thePauseIsWorkedOutAgainOnTheChosenRepairAndEachStepCanBeUndone() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let before = try await f.note()
        let oldPause = try #require(before.pause)
        let child = try await deliverRepair(of: before.current.take, in: f, next: "Let him hesitate.")
        #expect(child.completedMovie?.digest != before.current.take.completedMovie?.digest)
        #expect(try before.repairs(in: f.project).map(\.id) == [child.id])

        let choice = try await before.choose(child.id, scene: f.scene, cut: f.cut, in: f.project)
        #expect(choice.edit.chosenTakeByShot[child.shotID] == child.id.uuidString)
        #expect(choice.edit.placements == f.edit.placements)
        // The earlier pause and repairs belong to the replaced take.
        #expect(throws: FilmConflict.self) { try oldPause.apply(in: f.project) }
        #expect(throws: StudioError.self) { try before.requireCurrent(6 ..< 8, in: f.project) }

        let after = try await DirectorNote.load(
            project: f.project, scene: f.scene, edit: choice.edit, cut: choice.cut,
            placementID: f.edit.placements[1].placementID, previousSceneID: f.earlier
        )
        #expect(after.current.take.repair?.next == "Let him hesitate.")
        #expect(try after.repairs(in: f.project).isEmpty)
        let pause = try #require(after.pause)
        let used = try #require(pause.preview.placements[1].url)
        #expect(try RunArtifacts.sha256(of: used) == child.completedMovie?.digest)
        #expect(pause.atFrame == oldPause.atFrame && pause.changes == oldPause.changes)
        try pause.apply(in: f.project)
        // Going back needs the pause undone first, and undoing it keeps the repair.
        #expect(throws: FilmConflict.self) { try choice.undo(in: f.project) }
        try pause.undo(in: f.project)
        #expect(try f.project.edit(for: f.scene.id) == choice.edit)
        try choice.undo(in: f.project)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }

    @Test func anUnfinishedDamagedOrStaleRepairNeverEntersTheCut() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        var child = try await deliverRepair(of: note.current.take, in: f, next: nil)
        func refused() async throws {
            await #expect(throws: StudioError.self) {
                try await note.choose(child.id, scene: f.scene, cut: f.cut, in: f.project)
            }
        }
        child.execution.state = .failed
        try f.project.saveTake(child, sceneID: f.scene.id)
        try await refused()
        child.execution.state = .done
        try f.project.saveTake(child, sceneID: f.scene.id)

        let movie = try f.project.directory.appendingPathComponent(#require(child.completedMovie).relativePath)
        let bytes = try Data(contentsOf: movie)
        try (bytes + Data([0, 0, 0, 8]) + Data("free".utf8)).write(to: movie)
        try await refused()
        try bytes.write(to: movie)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)

        var moved = f.edit
        moved.chosenTakeByShot[child.shotID] = child.id.uuidString
        try f.project.saveEdit(moved, replacing: f.edit, for: f.scene.id)
        try await refused()
        #expect(try f.project.edit(for: f.scene.id) == moved)
    }

    /// The trims stay equal, so only the whole edit shows that something else changed during the check.
    @Test func anEditMadeWhileTheRepairIsCheckedIsKept() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        let child = try await deliverRepair(of: note.current.take, in: f, next: nil)
        let choosing = Task { try await note.choose(child.id, scene: f.scene, cut: f.cut, in: f.project) }
        await Task.yield()
        var louder = f.edit
        louder.loudness = LoudnessTarget.allCases.first { $0 != f.edit.loudness }
        try f.project.saveEdit(louder, replacing: f.edit, for: f.scene.id)
        await #expect(throws: (any Error).self) { _ = try await choosing.value }
        #expect(try f.project.edit(for: f.scene.id) == louder)
    }

    @Test func theSheetTakesTheRepairThenOffersTheWaitingPause() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let session = StudioSession.withLab(film: f.project)
        let source = try await f.note().current.take
        let child = try await deliverRepair(
            of: source, in: f, next: "Let him hesitate.", later: "the coat is grey"
        )
        let controls = ShotControls(content: sheet(for: f, in: session, lab: StandInLab { _ in
            Self.reply([
                Self.answer(["the coat is grey"], .region, "Match the red tweed coat.", box: [0, 0, 500, 1000]),
            ])
        }))
        defer { controls.close() }
        try await controls.press("Use this repair")
        try await controls.requireText("The repair is in the cut")
        let repaired = try f.project.edit(for: f.scene.id)
        #expect(repaired.chosenTakeByShot[source.shotID] == child.id.uuidString)
        let undo = try #require(session.filmUndo)
        #expect(undo.undoName == "Use repair")
        // The note goes on with what the repair left undone.
        #expect(controls.words(in: "Director’s instructions") == "the coat is grey")
        try await controls.press("Apply pause only")
        try await controls.requireText("Undo pause")
        // The pause is still there beside the next repair, and when the note is revised.
        try await controls.press("Propose changes")
        try await controls.requireText("Review repair and price…")
        try await controls.press("Undo pause")
        try await controls.press("Revise note or marks")
        try await controls.requireText("Propose changes")
        try await controls.requireText("Apply pause only")
        #expect(undo.undoName == "Use repair" && undo.redoName == "Add pause")
        #expect(try f.project.edit(for: f.scene.id) == repaired)
        try await controls.press("Go back to the earlier take")
        try await controls.requireText("Use this repair")
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        #expect(session.compute.jobs.records.isEmpty)
    }

    /// The second repair is made from the first, so going back has to pass through it.
    @Test func chainedRepairsAreUndoneOneAtATime() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let session = makeTestSession()
        session.production = f.project
        let source = try await f.note().current.take
        let first = try await deliverRepair(of: source, in: f, next: nil)
        let second = try await deliverRepair(of: first, in: f, next: nil)
        let controls = ShotControls(content: sheet(for: f, in: session, lab: StandInLab { _ in "" }))
        defer { controls.close() }
        func chosen() throws -> String? {
            try f.project.edit(for: f.scene.id).chosenTakeByShot[source.shotID]
        }
        // The note reloads after each step, and its buttons wait for that.
        func press(_ label: String) async throws {
            try #require(await eventually { controls.find(label, control: true)?.isAccessibilityEnabled?() == true })
            try await controls.press(label)
        }
        for repair in [first, second] {
            try await press("Use this repair")
            try #require(await eventually { (try? chosen()) == repair.id.uuidString })
        }
        try await press("Go back to the earlier take")
        #expect(try chosen() == first.id.uuidString)
        // The note works again on the first repair, and still knows the way back from it.
        try await controls.requireText("Use this repair")
        try await press("Go back to the earlier take")
        try await controls.requireText("Use this repair")
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }
}
