import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// What saving and Undo must never do: leave the film's folder, bring back something that is gone, or take back a
/// change nobody asked about.
@MainActor @Suite("Limits of a film's Undo")
struct FilmHistorySafetyTests {
    private typealias Film = FilmHistoryTests.Film

    /// A folder outside the film, and a way to put a link to it inside.
    private struct Outside {
        let folder = temporaryTestDirectory("outside")

        init() throws {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }

        func replace(_ url: URL, with name: String? = nil) throws {
            let files = FileManager.default
            try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            if files.fileExists(atPath: url.path) { try files.removeItem(at: url) }
            try files.createSymbolicLink(
                at: url, withDestinationURL: name.map { folder.appendingPathComponent($0) } ?? folder
            )
        }

        func remove() {
            try? FileManager.default.removeItem(at: folder)
        }
    }

    // MARK: Links

    @Test func aLinkedShotFolderIsNeitherReadNorWritten() throws {
        let film = try Film(), outside = try Outside()
        defer { film.remove(); outside.remove() }
        let base = try film.reopened.plan(sceneID: film.scene.id, shot: film.shot)
        try film.type("Ava waits.")
        let folder = film.root.appendingPathComponent("scenes/\(film.scene.id)/shots/\(film.shot.id)")
        let elsewhere = outside.folder.appendingPathComponent("plan.json")
        try FileManager.default.copyItem(at: folder.appendingPathComponent("plan.json"), to: elsewhere)
        try outside.replace(folder)
        let kept = try Data(contentsOf: elsewhere)

        #expect(throws: StudioError.self) { try film.reopened.plan(sceneID: film.scene.id, shot: film.shot) }
        #expect(throws: StudioError.self) { try film.type("Ava leaves.", over: base) }
        #expect(throws: StudioError.self) { try film.history.undo() }
        #expect(try Data(contentsOf: elsewhere) == kept)
    }

    @Test func aLinkedHistoryIsNeitherReadNorWrittenAndTheFilmStillSaves() throws {
        let film = try Film(), outside = try Outside()
        defer { film.remove(); outside.remove() }
        try film.type("Ava waits.")
        let step = try #require(film.stepFiles.last)
        try FileManager.default.copyItem(
            at: film.steps.appendingPathComponent(step), to: outside.folder.appendingPathComponent(step)
        )
        try outside.replace(film.steps)

        guard case .nothing = try film.history.undo() else {
            Issue.record("Undo used a step from outside the film.")
            return
        }
        try film.louder(.minus16)
        #expect(try film.project.edit(for: film.scene.id).loudness == .minus16)
        #expect(try film.text == "Ava waits.")
        #expect(try FileManager.default.contentsOfDirectory(atPath: outside.folder.path) == [step])
    }

    /// The film opens, and the scene is listed as one that can't be opened.
    @Test func aLinkedBlockoutIsNotOpenedAndAnOpenEditorCannotSaveThroughIt() throws {
        let film = try Film(), outside = try Outside()
        defer { film.remove(); outside.remove() }
        let store = try film.project.sceneStore(for: film.scene)
        let elsewhere = outside.folder.appendingPathComponent("shots.json")
        try FileManager.default.copyItem(at: film.project.shotsURL(for: film.scene.id), to: elsewhere)
        let kept = try Data(contentsOf: elsewhere)
        try outside.replace(film.project.shotsURL(for: film.scene.id), with: "shots.json")

        #expect(throws: StudioError.self) { try store.perform(.renameShot(film.shot.id, name: "Doorway")) }
        #expect(throws: StudioError.self) { try film.project.sceneStore(for: film.scene) }
        let reopened = try film.reopened
        #expect(reopened.scenes.isEmpty && reopened.brokenScenes.map(\.id) == [film.scene.id])
        #expect(reopened.brokenScenes.first?.reason.contains("link") == true)
        #expect(try Data(contentsOf: elsewhere) == kept)
    }

    // MARK: Things that are gone

    @Test func undoNeverApprovesARecordingThatWasDeleted() throws {
        let film = try Film()
        defer { film.remove() }
        var project = try film.reopened
        let ava = project.assets[0].id
        let first = try ScreenplayVoiceTests.approve(["One."], for: ava, in: &project)
        let second = try ScreenplayVoiceTests.approve(["Two."], for: ava, in: &project)
        try project.removeVoiceRecording(first.id, from: ava)

        let session = makeTestSession()
        session.production = project
        let undo = try #require(session.filmUndo)
        undo.undo()
        #expect(try film.reopened.assets[0].voiceCasting?.approvedRecordingID == second.id)
        #expect(undo.notice?.text.contains("can’t be undone") == true)
        // The approval before it went the same way, so there is nothing left to take back.
        #expect(!undo.canUndo)
    }

    /// A World version can take an appearance out of the film, and that isn't a step.
    @Test func undoNeverCastsAnAppearanceTheWorldTookAway() throws {
        let film = try Film(), worlds = temporaryTestDirectory("worlds")
        defer { film.remove(); try? FileManager.default.removeItem(at: worlds) }
        let library = WorldLibrary(root: worlds)
        var project = try film.reopened
        try project.saveToWorld(Set(project.entries.map(\.id)), note: "Start", in: library)
        let start = project.world.version
        let raincoat = try project.addAppearance(named: "Raincoat", copying: project.assets[0].id)
        try project.saveToWorld(Set(project.entries.map(\.id)), note: "Raincoat", in: library)
        try project.editPlan(film.shot, in: film.scene) { $0.routes = [ShotRoute(slug: raincoat.slug)] }
        try project.editPlan(film.shot, in: film.scene) { $0.routes = [] }
        try project.useWorldVersion(start, in: library)
        #expect(!project.assets.contains { $0.id == raincoat.id })

        guard case let .gone(step) = try film.history.undo() else {
            Issue.record("The appearance is gone, so the step can’t be taken back.")
            return
        }
        #expect(step.name == "Change cast and references")
        #expect(try film.reopened.plan(sceneID: film.scene.id, shot: film.shot).routes.isEmpty)
    }

    // MARK: Defaults

    @Test func aNewShotInAnOpenSceneFollowsUndoneFilmDefaults() throws {
        let film = try Film()
        defer { film.remove() }
        let session = makeTestSession()
        session.production = try film.reopened
        session.openScene(film.scene.id)
        let store = try #require(session.sceneShots), undo = try #require(session.filmUndo)
        try session.production?.saveDefaultRenderModel(.ltx25)
        session.saveFilmDefaults(shape: .cinema)
        func newShot() throws -> Shot {
            let id = try store.createShot(in: film.scene.id)
            return try #require(store.document.scenes[0].shots.first { $0.id == id })
        }
        let before = try newShot()
        #expect(before.model == .ltx25 && before.canvas == ShotAspect.cinema.startingCanvas)

        for _ in 1 ... 3 {
            undo.undo()
        }
        let after = try newShot()
        #expect(after.model == .h3 && after.canvas == ShotAspect.portrait.startingCanvas)
    }

    // MARK: Another copy of Studio

    /// The other save is under way when the sheet's button is pressed, and lands first.
    @Test func takingBackACutNeverUndoesAChangeThatLandsMeanwhile() throws {
        let film = try Film()
        defer { film.remove() }
        let original = try film.project.edit(for: film.scene.id)
        try film.louder(.minus16)
        let updated = try film.project.edit(for: film.scene.id)
        let history = film.history, place = film.project.place(film.scene.id)
        let plan = FilmFile.plan(film.scene.id, film.shot.id)
        var written = try film.project.plan(sceneID: film.scene.id, shot: film.shot)
        written.writtenShot = "Ava waits."
        let value = try FilmFile.json(written)

        let saving = DispatchSemaphore(value: 0), saved = DispatchSemaphore(value: 0)
        Thread.detachNewThread {
            try? history.save(FilmChange(name: "Edit shot text", author: .agent, place: place)) { other in
                saving.signal()
                Thread.sleep(forTimeInterval: 0.3)
                try other.write(value, to: plan)
            }
            saved.signal()
        }
        try #require(saving.wait(timeout: .now() + 5) == .success)
        try film.project.takeBack(updated, to: original, for: film.scene.id, as: "Put take back")
        try #require(saved.wait(timeout: .now() + 5) == .success)

        #expect(try film.text == "Ava waits.")
        #expect(try film.project.edit(for: film.scene.id) == original)
        #expect(film.history.latest().undo?.name == "Put take back")
    }
}
