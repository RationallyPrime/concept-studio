import Foundation
import Observation
import PrevisCore
import ShotsMedia

/// The free changes to the cut from one note: each can be compared, saved and undone. A change is worked out on the cut
/// as it is now, so the others are prepared again after every step.
@MainActor @Observable final class DirectorCutDesk {
    private let project: ProductionProject
    private let scene: PrevisScene
    let placementID: UUID
    /// The cut as this note last left it.
    private(set) var edit: SceneEdit
    private(set) var cut: SceneCut
    /// Saved, the newest last.
    private(set) var applied: [DirectorCutChange] = []
    private(set) var working = false
    /// The change the two players show.
    private(set) var shown: DirectorCutChange.Kind?
    let clock = TakeReviewClock()
    private var asked: [DirectorCutChange.Kind] = []
    private var ready: [DirectorCutChange] = []

    init(project: ProductionProject, scene: PrevisScene, placementID: UUID, edit: SceneEdit, cut: SceneCut) {
        self.project = project
        self.scene = scene
        self.placementID = placementID
        self.edit = edit
        self.cut = cut
    }

    /// The change, saved or not. Nil when this cut can't have it.
    func change(_ kind: DirectorCutChange.Kind) -> DirectorCutChange? {
        (applied + ready).first { $0.kind == kind }
    }

    func isApplied(_ kind: DirectorCutChange.Kind) -> Bool {
        applied.contains { $0.kind == kind }
    }

    /// Each saved change was made on the one before it, so they come off in turn.
    func canUndo(_ kind: DirectorCutChange.Kind) -> Bool {
        applied.last?.kind == kind
    }

    /// The source frames the shot plays now.
    var plays: Range<Int>? {
        cut.placements.first { $0.id == placementID }.map { $0.inFrame ..< $0.outFrameExclusive }
    }

    func offer(_ kinds: [DirectorCutChange.Kind]) async throws {
        asked = kinds
        try await prepare()
        if let first = kinds.first(where: { change($0) != nil }) { try await show(first) }
    }

    func show(_ kind: DirectorCutChange.Kind) async throws {
        guard let change = change(kind) else { return }
        clock.pause()
        try await change.compare(on: clock)
        shown = kind
    }

    func apply(_ kind: DirectorCutChange.Kind) async throws {
        guard !working, let change = ready.first(where: { $0.kind == kind }) else { return }
        clock.pause()
        try change.apply(in: project)
        applied.append(change)
        (edit, cut) = (change.proposed, change.preview)
        try await prepare()
    }

    func undo(_ kind: DirectorCutChange.Kind) async throws {
        guard !working, let change = applied.last, change.kind == kind else { return }
        clock.pause()
        try change.undo(in: project)
        applied.removeLast()
        (edit, cut) = (change.original, change.before)
        try await prepare()
    }

    private func prepare() async throws {
        working = true
        defer { working = false }
        var found: [DirectorCutChange] = []
        for kind in asked where !isApplied(kind) {
            if let change = try await DirectorCutChange.prepare(
                kind, for: placementID, in: project, scene: scene, edit: edit, cut: cut
            ) { found.append(change) }
        }
        ready = found
        // What the players show was worked out on another cut, unless it is the change just saved.
        if let shown, !isApplied(shown) {
            if change(shown) == nil {
                self.shown = nil
                clock.configure([], plannedFrames: 1)
            } else { try await show(shown) }
        }
    }
}
