import AppKit
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
@Suite("Undo in Edit")
struct SceneEditHistoryTests {
    @MainActor
    private struct Fixture {
        let root = temporaryTestDirectory("edit-undo")
        let preferences = IsolatedDefaults()
        let session: StudioSession
        let project: ProductionProject
        let scene: PrevisScene
        let start: SceneEdit

        init() throws {
            session = makeTestSession(preferences: preferences.defaults)
            var project = try ProductionProject.create(at: root)
            scene = try project.createScene(named: "Kitchen")
            for _ in 0 ..< 2 {
                try project.addToScene(shotID: scene.shots[0].id, sceneID: scene.id)
            }
            self.project = project
            start = try project.edit(for: scene.id)
            session.production = project
            session.openScene(scene.id, edit: true)
        }

        var saved: SceneEdit {
            get throws { try ProductionProject.open(at: root).edit(for: scene.id) }
        }

        var history: SceneEditHistory {
            session.editHistory(for: scene.id)
        }

        func change(_ name: String, _ mutate: (inout SceneEdit) throws -> Void) throws -> SceneEdit {
            let before = try project.edit(for: scene.id)
            var after = before
            try mutate(&after)
            try project.saveEdit(after, replacing: before, for: scene.id)
            history.record(name, from: before, to: after)
            return after
        }

        func remove() {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
    }

    @Test func commandZInEditStepsThroughTheCutAndLeavesBlockoutAlone() throws {
        let f = try Fixture()
        defer { f.remove() }
        let store = try #require(f.session.sceneShots)
        try store.perform(.renameShot(f.scene.shots[0].id, name: "Doorway"))
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 100, height: 100), styleMask: [.borderless],
            backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        let owner = WindowCloseGuard.Coordinator(session: f.session)
        window.delegate = owner
        defer { window.close() }
        let commands = ShotsUndoCommandState(currentWindow: { window })
        let target = try #require(commands.activeTarget(for: f.session))
        #expect(!commands.canUndo(in: target))

        let id = f.start.placements[0].placementID
        let trimmed = try f.change("trim") { try $0.trim(id, first: 2, last: 9, frameCount: 22) }
        let removed = try f.change("removal") { $0.placements.removeLast() }
        commands.undo(in: target)
        #expect(try f.saved == trimmed)
        commands.undo(in: target)
        #expect(try f.saved == f.start && !commands.canUndo(in: target))
        commands.redo(in: target)
        commands.redo(in: target)
        #expect(try f.saved == removed && !commands.canRedo(in: target))
        #expect(store.currentScene?.shots.first?.name == "Doorway" && store.canUndo)
    }

    @Test func aTakeChosenElsewhereIsNeverUndoneByAnOlderStep() throws {
        let f = try Fixture()
        defer { f.remove() }
        let louder = try f.change("loudness") { $0.loudness = .minus16 }
        var chosen = louder
        chosen.chosenTakeByShot[f.scene.shots[0].id] = UUID().uuidString
        try f.project.saveEdit(chosen, replacing: louder, for: f.scene.id)
        f.history.undo()
        #expect(try f.saved == chosen)
        #expect(f.session.errorMessage != nil)
        f.history.reconcile(with: chosen)
        #expect(!f.history.canUndo && !f.history.canRedo)
    }

    @Test func choosingATakeIsAStepThatPutsTheEarlierEditBack() async throws {
        let f = try Fixture()
        defer { f.remove() }
        let shot = f.scene.shots[0].id
        let take = try await ProductionMovieFixture.deliver(in: f.project, sceneID: f.scene.id, shotID: shot, frames: 9)
        let chooser = ShotControls(content: Text("Takes").modifier(TakeChoiceModifier(
            session: f.session, project: f.project, sceneID: f.scene.id, shotID: shot,
            requested: .constant(take.id), onChoose: { _ in }, onError: { f.session.errorMessage = "\($0)" }
        )))
        defer { chooser.close() }
        #expect(await eventually { f.history.canUndo })
        #expect(f.history.done.map(\.name) == ["take choice"])
        #expect(try f.saved.chosenTakeByShot[shot] == take.id.uuidString)
        f.history.undo()
        #expect(try f.saved == f.start && f.session.errorMessage == nil)
    }

    @Test func commandZOnAShotPageTakesBackTheLatestStepAndNothingFromBlockoutOrEdit() throws {
        let f = try Fixture()
        defer { f.remove() }
        let store = try #require(f.session.sceneShots)
        let shot = f.scene.shots[0].id
        var name: String? {
            store.currentScene?.shots.first?.name
        }
        let cut = try f.change("loudness") { $0.loudness = .minus16 }
        f.session.openScene(f.scene.id)
        f.session.editingBlockout = true
        try store.perform(.renameShot(shot, name: "Changed in Blockout"))
        f.session.showShotStep(.takes)
        let page = try #require(f.session.undoTarget)
        #expect(!page.canUndo)

        let chosen = try f.change("take choice") { $0.chosenTakeByShot[shot] = UUID().uuidString }
        try store.perform(.renameShot(shot, name: "Changed on the page"))
        page.undo()
        #expect(try name == "Changed in Blockout" && f.saved == chosen)
        page.undo()
        #expect(try f.saved == cut && !page.canUndo && name == "Changed in Blockout")
        page.redo()
        #expect(try f.saved == chosen && name == "Changed in Blockout")
        page.redo()
        #expect(name == "Changed on the page" && !page.canRedo)

        page.undo()
        page.undo()
        try store.perform(.renameShot(shot, name: "Something newer"))
        #expect(!page.canRedo)
        // The take choice undone before the newer step stays undone.
        page.undo()
        page.redo()
        #expect(try name == "Something newer" && f.saved == cut && !page.canRedo)

        f.session.editingBlockout = true
        #expect(f.session.undoTarget === store)
    }

    @Test func aCutChangedElsewhereNeverLeavesCommandZStuckOnAShotPage() throws {
        let f = try Fixture()
        defer { f.remove() }
        let store = try #require(f.session.sceneShots)
        let shot = f.scene.shots[0].id
        var name: String? {
            store.currentScene?.shots.first?.name
        }
        func changeElsewhere(_ mutate: (inout SceneEdit) -> Void) throws -> SceneEdit {
            let before = try f.project.edit(for: f.scene.id)
            var after = before
            mutate(&after)
            try f.project.saveEdit(after, replacing: before, for: f.scene.id)
            return after
        }
        f.session.openScene(f.scene.id)
        f.session.showShotStep(.takes)
        let page = try #require(f.session.undoTarget)
        let original = name

        try store.perform(.renameShot(shot, name: "First"))
        _ = try f.change("take choice") { $0.chosenTakeByShot[shot] = UUID().uuidString }
        let outside = try changeElsewhere { $0.loudness = .minus16 }
        page.undo()
        #expect(try name == original && f.saved == outside && f.session.errorMessage == nil && !page.canUndo)
        page.redo()
        #expect(name == "First")

        // A take choice that can no longer be redone doesn't hold back the Redo under it.
        _ = try f.change("take choice") { $0.chosenTakeByShot[shot] = UUID().uuidString }
        try store.perform(.renameShot(shot, name: "Second"))
        page.undo()
        page.undo()
        let again = try changeElsewhere { $0.loudness = nil }
        page.redo()
        page.redo()
        #expect(try name == "Second" && f.saved == again && f.session.errorMessage == nil && !page.canRedo)
    }

    /// The director's note sheet can take its own pause back.
    @Test func aStepTakenBackInAnotherSheetCanStillBeRedone() throws {
        let f = try Fixture()
        defer { f.remove() }
        let moved = try f.change("move") { $0.move($0.placements[1].placementID, to: 0) }
        let paused = try f.change("pause") { $0.loudness = .minus16 }
        try f.project.saveEdit(moved, replacing: paused, for: f.scene.id)
        f.history.reconcile(with: moved)
        #expect(f.history.done.map(\.name) == ["move"] && f.history.undone.map(\.name) == ["pause"])
        f.history.redo()
        #expect(try f.saved == paused)
    }

    @Test func theEditScreenNamesTheStepAndShowsTheRestoredCut() async throws {
        let f = try Fixture()
        defer { f.remove() }
        _ = try f.change("removal") { $0.placements.removeAll() }
        let controls = ShotControls(content: ProductionEditView(session: f.session).frame(width: 980, height: 680))
        defer { controls.close() }
        try await controls.requireText("Add a shot to start the cut.")
        try await controls.press("Undo removal")
        try await controls.requireText("Redo removal")
        #expect(await eventually { !controls.containsText("Add a shot to start the cut.") })
        #expect(try f.saved == f.start)
    }
}
