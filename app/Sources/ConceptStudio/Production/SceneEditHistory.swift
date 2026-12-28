import Foundation
import Observation
import PrevisCore

/// What the Undo and Redo commands act on in the workspace in front.
@MainActor
protocol StudioUndoTarget: AnyObject {
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    func undo()
    func redo()
}

extension ShotsStore: StudioUndoTarget {}

/// The changes made to one scene's edit while the production is open. A step applies only when the saved edit is
/// exactly the one it left behind, so it never overwrites a take choice or repair made elsewhere.
@MainActor
@Observable
final class SceneEditHistory: StudioUndoTarget {
    struct Change {
        let name: String
        let before: SceneEdit
        let after: SceneEdit
    }

    private weak var session: StudioSession?
    private let sceneID: SceneID
    private(set) var done: [Change] = []
    private(set) var undone: [Change] = []
    /// Counts the steps taken, so the open cut reloads after each.
    private(set) var steps = 0

    init(session: StudioSession, sceneID: SceneID) {
        self.session = session
        self.sceneID = sceneID
    }

    var canUndo: Bool {
        !done.isEmpty
    }

    var canRedo: Bool {
        !undone.isEmpty
    }

    func record(_ name: String, from before: SceneEdit, to after: SceneEdit) {
        guard before != after else { return }
        if done.last.map({ $0.after != before }) == true { done = [] }
        done.append(.init(name: name, before: before, after: after))
        undone = []
    }

    /// Records what Terminal or a connected AI app saved over the cut on screen, so Undo can take it back. True when
    /// the cut has to load again. With no cut on screen a load is under way and may have read the edit too early.
    func follow(_ shown: SceneEdit?) -> Bool {
        guard let shown else { return true }
        guard let saved = try? session?.production?.edit(for: sceneID), saved != shown else { return false }
        record("outside change", from: shown, to: saved)
        return true
    }

    /// The edit can change outside this history. One step taken elsewhere is followed; anything else ends it.
    func reconcile(with current: SceneEdit) {
        if done.last?.after == current || (done.isEmpty && undone.last?.before == current) { return }
        if let last = done.last, last.before == current {
            undone.append(done.removeLast())
        } else if done.isEmpty == false || undone.isEmpty == false {
            done = []
            undone = []
        }
    }

    func undo() {
        guard let change = done.last, save(change.before, replacing: change.after) else { return }
        undone.append(done.removeLast())
    }

    func redo() {
        guard let change = undone.last, save(change.after, replacing: change.before) else { return }
        done.append(undone.removeLast())
    }

    private func save(_ edit: SceneEdit, replacing current: SceneEdit) -> Bool {
        guard let session, let project = session.production else { return false }
        defer { steps += 1 }
        do {
            try project.requireWritableScene(sceneID)
            try project.saveEdit(edit, replacing: current, for: sceneID)
            return true
        } catch {
            session.errorMessage = StudioSession.describe(error)
            return false
        }
    }
}

extension StudioSession {
    func editHistory(for sceneID: SceneID) -> SceneEditHistory {
        if let history = editHistories[sceneID] { return history }
        let history = SceneEditHistory(session: self, sceneID: sceneID)
        editHistories[sceneID] = history
        return history
    }

    func addToScene(_ shotID: ShotID, in sceneID: SceneID, of project: ProductionProject) throws {
        let before = try project.edit(for: sceneID)
        try project.addToScene(shotID: shotID, sceneID: sceneID)
        try editHistory(for: sceneID).record("added shot", from: before, to: project.edit(for: sceneID))
    }

    var undoTarget: (any StudioUndoTarget)? {
        if workspace.isShots { return shots }
        if case .sceneEdit = workspace { return selectedSceneID.map(editHistory) }
        return nil
    }
}
