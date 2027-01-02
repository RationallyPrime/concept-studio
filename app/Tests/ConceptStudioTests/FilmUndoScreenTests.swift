import AppKit
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// What a person sees on a film's screens when something is undone, or saved by another process.
@MainActor @Suite("Undo and outside changes on film screens")
struct FilmUndoScreenTests {
    @MainActor
    private struct Film {
        let root = temporaryTestDirectory("film-screens")
        let preferences = IsolatedDefaults()
        let session: StudioSession
        let project: ProductionProject
        let scene: PrevisScene

        init() throws {
            var project = try ProductionProject.create(at: root)
            scene = try project.createScene(named: "Kitchen")
            session = makeTestSession(preferences: preferences.defaults)
            session.production = project
            self.project = project
        }

        var part: FilmPart {
            .shotText(scene.id, scene.shots[0].id)
        }

        /// The separate process an AI app talks to. It opens the film for itself.
        func agent(_ words: String) throws {
            let other = try ProductionProject.open(at: root)
            try other.change(part, to: words, basedOn: other.read(part).version, by: .agent, named: "Rewrite shot")
        }

        func heardOutsideChange() {
            session.followOutsideEdit(Notification(name: OutsideEdit.saved, object: project.id.uuidString))
        }

        func remove() {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func wordsTypedOverANewerSaveWaitForTheirWriterToChoose() async throws {
        let film = try Film()
        defer { film.remove() }
        let session = film.session
        session.openScene(film.scene.id)
        session.showShotStep(.setup)
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.write("Ava waits.", in: "Shot")
        #expect(try film.project.read(film.part).text == "Ava waits.")
        try film.agent("Ava opens the door.")

        // The window hasn't heard of it yet when the next words are typed.
        try await controls.write(" Nora knocks.", in: "Shot")
        let conflict = try #require(session.conflict)
        #expect(conflict.saved == "Ava opens the door.")
        #expect(conflict.mine.contains("Ava waits.") && conflict.mine.contains("Nora knocks."))
        #expect(try film.project.read(film.part).text == "Ava opens the door.")
        try #require(await eventually { controls.words(in: "Shot") == "Ava opens the door." })
        session.conflict = nil
        conflict.keepMine()
        #expect(try film.project.read(film.part).text == conflict.mine)
        try #require(await eventually { controls.words(in: "Shot") == conflict.mine })

        try film.agent("Ava sits down.")
        film.heardOutsideChange()
        try #require(await eventually { controls.words(in: "Shot") == "Ava sits down." })
        #expect(session.undoTarget?.undoName == "Rewrite shot")
        session.undoTarget?.undo()
        try #require(await eventually { controls.words(in: "Shot") == conflict.mine })
        #expect(session.conflict == nil && session.errorMessage == nil)
    }

    @Test func theEditScreenNamesTheStepAndShowsTheRestoredCut() async throws {
        let film = try Film()
        defer { film.remove() }
        try film.project.addToScene(shotID: film.scene.shots[0].id, sceneID: film.scene.id)
        let start = try film.project.edit(for: film.scene.id)
        var empty = start
        empty.placements.removeAll()
        try film.project.saveEdit(empty, replacing: start, for: film.scene.id, as: "Remove from cut")
        film.session.openScene(film.scene.id, edit: true)
        let controls = ShotControls(content: ProductionEditView(session: film.session).frame(width: 980, height: 680))
        defer { controls.close() }
        try await controls.requireText("Add a shot to start the cut.")
        try await controls.press("Undo Remove from cut")
        try await controls.requireText("Redo Remove from cut")
        #expect(await eventually { !controls.containsText("Add a shot to start the cut.") })
        #expect(try film.project.edit(for: film.scene.id) == start)
    }
}
