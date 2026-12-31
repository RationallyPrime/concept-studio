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

/// One count for the steps of every history, so the shot page can tell which of two was taken last.
@MainActor
enum UndoOrder {
    private static var last = 0

    static func next() -> Int {
        last += 1
        return last
    }
}

/// A history whose steps can be put in order with another's.
@MainActor
protocol OrderedUndoHistory: StudioUndoTarget {
    var lastDone: Int? { get }
    var lastUndone: Int? { get }
}

extension ShotsStore: OrderedUndoHistory {}

/// The changes made to one scene's edit while the production is open. A step applies only when the saved edit is
/// exactly the one it left behind, so it never overwrites a take choice or repair made elsewhere.
@MainActor
@Observable
final class SceneEditHistory: OrderedUndoHistory {
    struct Change {
        let name: String
        let before: SceneEdit
        let after: SceneEdit
        let order: Int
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

    var lastDone: Int? {
        done.last?.order
    }

    var lastUndone: Int? {
        undone.last?.order
    }

    func record(_ name: String, from before: SceneEdit, to after: SceneEdit) {
        guard before != after else { return }
        if done.last.map({ $0.after != before }) == true { done = [] }
        done.append(.init(name: name, before: before, after: after, order: UndoOrder.next()))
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

/// Cmd+Z on a shot page takes back the latest step, whether it changed the shot or chose a take. The page doesn't
/// show what is done in Blockout or Edit, so nothing from before the last visit to either is taken back here.
@MainActor
final class ShotPageHistory: StudioUndoTarget {
    private weak var session: StudioSession?
    /// The steps undone here that Redo can still bring back, latest last. Each history keeps its own undone steps
    /// when the other one changes.
    private var undone: [Int] = []
    private var lastUndo = 0

    init(session: StudioSession) {
        self.session = session
    }

    private var histories: [any OrderedUndoHistory] {
        guard let session, let shots = session.sceneShots, let sceneID = session.selectedSceneID else { return [] }
        return [shots, session.editHistory(for: sceneID)]
    }

    private var undoStep: (any OrderedUndoHistory)? {
        let floor = session?.shotPageFloor ?? 0
        return histories
            .filter { ($0.lastDone ?? 0) > floor }
            .max { ($0.lastDone ?? 0) < ($1.lastDone ?? 0) }
    }

    /// A newer step done since the last Undo ends Redo.
    private var redoStep: (any OrderedUndoHistory)? {
        let histories = histories
        let newest = max(session?.shotPageFloor ?? 0, histories.compactMap(\.lastDone).max() ?? 0)
        guard let step = undone.last, step > newest else { return nil }
        return histories.first { $0.lastUndone == step }
    }

    var canUndo: Bool {
        undoStep?.canUndo == true
    }

    var canRedo: Bool {
        redoStep?.canRedo == true
    }

    /// Forgets the take choices that a cut changed elsewhere has left unable to apply, so that Undo and Redo reach the
    /// steps under them. That change doesn't become a step here: the page doesn't show the cut.
    func dropStaleSteps() {
        guard let session, let sceneID = session.selectedSceneID,
              let saved = try? session.production?.edit(for: sceneID) else { return }
        let history = session.editHistory(for: sceneID)
        let before = history.undone.map(\.order)
        history.reconcile(with: saved)
        let dropped = Set(before).subtracting(history.undone.map(\.order))
        undone.removeAll { dropped.contains($0) }
    }

    func undo() {
        dropStaleSteps()
        guard let history = undoStep, let step = history.lastDone else { return }
        history.undo()
        guard history.lastUndone == step else { return }
        // A step taken after the last Undo leaves behind whatever was undone before it.
        if step > lastUndo { undone = [] }
        undone.append(step)
        lastUndo = UndoOrder.next()
    }

    func redo() {
        dropStaleSteps()
        guard let history = redoStep, let step = undone.last else { return }
        history.redo()
        if history.lastDone == step { undone.removeLast() }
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
        // A scene with no shot yet shows Blockout.
        if case .sceneShots = workspace, !editingBlockout, sceneShots?.currentShot != nil {
            let history = shotPageHistory ?? ShotPageHistory(session: self)
            shotPageHistory = history
            return history
        }
        if workspace.isShots { return shots }
        if case .sceneEdit = workspace { return selectedSceneID.map(editHistory) }
        return nil
    }
}
