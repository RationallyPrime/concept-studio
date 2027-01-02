import Foundation
import Observation
import PrevisCore

/// What the Undo and Redo commands act on in the workspace in front.
@MainActor
protocol StudioUndoTarget: AnyObject {
    var canUndo: Bool { get }
    var canRedo: Bool { get }
    /// What the menu calls the next step, when it has a name.
    var undoName: String? { get }
    var redoName: String? { get }
    func undo()
    func redo()
}

/// The open film's Undo in the window. Every film screen shares it, so Cmd+Z takes back the latest change wherever it
/// was made and whoever made it, and says what that was and where.
@MainActor @Observable
final class FilmUndo: StudioUndoTarget {
    struct Notice: Equatable, Identifiable {
        let id = UUID()
        let text: String
        let place: FilmPlace
    }

    private weak var session: StudioSession?
    @ObservationIgnored private let history: FilmHistory
    @ObservationIgnored private var observer: (any NSObjectProtocol)?
    private(set) var next: (undo: FilmStep?, redo: FilmStep?)
    /// What the last Undo or Redo did, until it has been read.
    var notice: Notice?

    init(session: StudioSession, film: URL) {
        self.session = session
        history = FilmHistory(film: film)
        next = history.latest()
        let path = history.film.path
        // The center tells objects apart by identity, and every path is a new string.
        observer = NotificationCenter.default.addObserver(
            forName: FilmHistory.changed, object: nil, queue: nil
        ) { [weak self] notification in
            guard notification.object as? String == path else { return }
            if Thread.isMainThread { MainActor.assumeIsolated { self?.refresh() } } else {
                Task { @MainActor in self?.refresh() }
            }
        }
    }

    isolated deinit {
        if let observer { NotificationCenter.default.removeObserver(observer) }
    }

    func refresh() {
        next = history.latest()
    }

    private var isWritable: Bool {
        session?.production?.isWritable == true
    }

    var canUndo: Bool {
        isWritable && (next.undo != nil || session?.sceneShots?.hasUnsavedEdit == true)
    }

    var canRedo: Bool {
        isWritable && next.redo != nil
    }

    var undoName: String? {
        session?.sceneShots?.unsavedEdit ?? next.undo?.name
    }

    var redoName: String? {
        next.redo?.name
    }

    func undo() {
        move(said: "Undid", failed: "undone", history.undo)
    }

    func redo() {
        move(said: "Redid", failed: "redone", history.redo)
    }

    private func move(said: String, failed: String, _ step: () throws -> FilmHistory.Outcome) {
        guard let session, isWritable, session.flushShots() else { return }
        do {
            switch try step() {
            case .nothing: break
            case let .moved(step):
                let by = step.author == .agent ? ", made by \(step.app ?? "your AI app")" : ""
                notice = Notice(text: "\(said) “\(step.name)”\(by) · \(step.place.title)", place: step.place)
                session.followFilm()
            case let .changedSince(step):
                notice = Notice(
                    text: "“\(step.name)” can’t be \(failed): \(step.place.title) has changed since. Nothing was lost.",
                    place: step.place
                )
            case let .gone(step):
                notice = Notice(
                    text: "“\(step.name)” can’t be \(failed): it needs something that is no longer in the film. "
                        + "Nothing was changed.",
                    place: step.place
                )
            }
        } catch { session.show(error) }
        refresh()
    }
}

extension StudioSession {
    var undoTarget: (any StudioUndoTarget)? {
        workspace.isProduction ? filmUndo : workspace.isShots ? shots : nil
    }

    /// Shows the film as it is on disk, after Undo, or after another copy of Studio saved it.
    func followFilm() {
        guard let current = production else { return }
        for store in sceneStores.values {
            store.reload()
        }
        do { production = try ProductionProject.open(at: current.directory) } catch {
            errorMessage = Self.describe(error)
        }
        filmUndo?.refresh()
        screenplay.reload(production)
        outsideEdits += 1
    }

    /// Says what went wrong. When something newer was there first, the film on screen catches up, and words that
    /// weren't saved stay until the person has chosen. `keepSaved` is for a screen that still shows those words, so
    /// that it can let go of them.
    func show(_ error: any Error, keepSaved: @escaping @MainActor () -> Void = {}) {
        guard let refused = error as? FilmConflict else { errorMessage = Self.describe(error); return }
        if let pending = refused.pending, pending.mine != pending.saved {
            conflict = WordsConflict(
                title: refused.place.title, saved: pending.saved, mine: pending.mine, keepSaved: keepSaved,
                keepMine: { [weak self] in self?.keepMine(refused) }
            )
        } else { errorMessage = refused.plainMessage }
        followFilm()
    }

    private func keepMine(_ refused: FilmConflict) {
        do {
            try production?.keepMine(refused)
            followFilm()
        } catch { show(error) }
    }

    /// Goes to where a step was made.
    func open(_ place: FilmPlace) {
        guard let production else { return }
        if let scene = place.scene, let found = production.scenes.first(where: { $0.id == scene }) {
            let shot = place.shot.flatMap { id in found.shots.first { $0.id == id }?.id }
            if case .sceneEdit = workspace, selectedSceneID == scene { return }
            openScene(scene, shotID: shot)
        } else if let appearance = place.appearance, production.assets.contains(where: { $0.id == appearance }) {
            castSelection = appearance
            selectCast()
        } else { selectProduction() }
    }
}
