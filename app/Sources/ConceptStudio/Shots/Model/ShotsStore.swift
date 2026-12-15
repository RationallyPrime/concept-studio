import Foundation
import Observation
import PrevisCore
import ShotsMedia

enum ShotsEditingError: Error, LocalizedError {
    case readOnly
    case finishCurrentEdit
    case missing(String)
    case duplicate(String)
    case assetsAndRoutingMayDisagree

    var errorDescription: String? {
        switch self {
        case .readOnly: "This Shots file is open read-only: it needs a newer version of ConceptStudio, "
            + "or it could not be read. It has been left as it is."
        case .finishCurrentEdit: "Finish or cancel the current edit before adding an entity or mark."
        case let .missing(name): "The \(name) is no longer in this project. Select it again and retry."
        case let .duplicate(id): "The identifier \(id) is already in this project. Create a new item instead."
        case .assetsAndRoutingMayDisagree:
            "The Shots file could not be saved, and the shot plan could not be put back. "
                + "This shot's assets and routing may disagree. Review Cast & References."
        }
    }
}

@MainActor @Observable
final class ShotsStore {
    var defaultRenderModel: ShotRenderModel = .h3
    let catalog: ContentCatalog
    private(set) var document: ShotsDocument
    let isReadOnly: Bool
    var currentSceneID: SceneID?
    var currentShotID: ShotID?
    var selection = ShotsSelection.none
    var tool = ShotsTool.select
    private var playheadIndex = 0
    var playhead: Int {
        get { min(max(0, playheadIndex), max(0, (currentShot?.frameCount ?? 1) - 1)) }
        set { playheadIndex = min(max(0, newValue), max(0, (currentShot?.frameCount ?? 1) - 1)) }
    }

    var playback: ShotsTimelinePlayback?
    var isPlaying: Bool {
        get { playback != nil }
        set { playback = newValue ? playback ?? .shot : nil }
    }

    /// Drawn in order, never saved or undoable; empty between gestures (`CONTRACTS.md` section 7).
    var preview: [ShotsCommand] = []
    var onError: (@MainActor (String) -> Void)?
    /// Where the project keeps its plate images (`Shots/Plates`); nil when the store has no project folder.
    var plateFolder: URL?
    var audioDirectory: URL? {
        saveURL.map { ScratchAudio.folder(beside: $0) }
    }

    @ObservationIgnored var scratchImports: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let saveURL: URL?
    typealias RestorePlan = (_ current: ShotsDocument, _ undo: Bool) throws -> Void
    /// Reads the companion file as it is now and returns the step that writes exactly that back.
    typealias PlanCheckpoint = () throws -> (() throws -> Void)
    private struct HistoryEntry {
        let document: ShotsDocument
        let restorePlan: RestorePlan?
        /// Set when undo and redo write shots.json at once (see `perform`'s `rollbackPlan`): taken before
        /// the companion file changes, so a failed shots write can put that file back as it was.
        var checkpointPlan: PlanCheckpoint?
    }

    /// Everything one edit or history step changes in memory, kept so a failed durable write can put it back.
    private struct Snapshot {
        let document: ShotsDocument
        let undo: [HistoryEntry]
        let redo: [HistoryEntry]
        let lastEdit: (key: ShotsCoalescingKey, time: ContinuousClock.Instant)?
        let dirty: Bool
        let sceneID: SceneID?
        let shotID: ShotID?
        let selection: ShotsSelection
        let playhead: Int
    }

    private var undoDocuments: [HistoryEntry] = []
    private var redoDocuments: [HistoryEntry] = []
    @ObservationIgnored private var lastEdit: (key: ShotsCoalescingKey, time: ContinuousClock.Instant)?
    @ObservationIgnored private var saveTask: Task<Void, Never>?
    @ObservationIgnored private var dirty = false
    @ObservationIgnored private var cachedScene: PrevisScene?
    @ObservationIgnored private var cachedShotID: ShotID?
    @ObservationIgnored private var cachedEvaluator: ShotEvaluator?

    init(catalog: ContentCatalog, document: ShotsDocument, saveURL: URL?, readOnly: Bool = false) {
        self.catalog = catalog
        self.document = document
        self.saveURL = saveURL
        isReadOnly = readOnly
        currentSceneID = document.scenes.first?.id
        currentShotID = document.scenes.first?.shots.first?.id
    }

    private var visibleDocument: ShotsDocument {
        guard !preview.isEmpty, !isReadOnly else { return document }
        var candidate = document
        do {
            try apply(preview, to: &candidate)
            return candidate
        } catch {
            return document
        }
    }

    var currentScene: PrevisScene? {
        visibleDocument.scenes.first { $0.id == currentSceneID }
    }

    var currentShot: Shot? {
        currentScene?.shots.first { $0.id == currentShotID }
    }

    var evaluator: ShotEvaluator? {
        guard let scene = currentScene, let shotID = currentShotID else { return nil }
        if cachedScene != scene || cachedShotID != shotID {
            cachedScene = scene
            cachedShotID = shotID
            cachedEvaluator = try? ShotEvaluator(scene: scene, shotID: shotID, catalog: catalog)
        }
        return cachedEvaluator
    }

    var frame: SceneFrame? {
        evaluator?.frame(playhead)
    }

    var canUndo: Bool {
        !isReadOnly && !undoDocuments.isEmpty
    }

    var canRedo: Bool {
        !isReadOnly && !redoDocuments.isEmpty
    }

    var problems: [ShotsProblem] {
        var candidate = document
        if !preview.isEmpty, !isReadOnly {
            do {
                try apply(preview, to: &candidate)
            } catch {
                return [ShotsProblem(severity: .error, message: error.localizedDescription)]
            }
        }
        return ShotsValidation.problems(in: candidate, catalog: catalog) + (evaluator?.warnings() ?? [])
    }

    func perform(
        _ command: ShotsCommand, coalescing: Bool = false, beforeCommit: () throws -> Void = {},
        restorePlan: RestorePlan? = nil, rollbackPlan: (() throws -> Void)? = nil,
        checkpointPlan: PlanCheckpoint? = nil
    ) throws {
        try perform(
            [command], coalescingKey: command.coalescingKey, coalescing: coalescing,
            restorePlan: restorePlan, beforeCommit: beforeCommit, rollbackPlan: rollbackPlan,
            checkpointPlan: checkpointPlan
        )
    }

    func perform(_ commands: [ShotsCommand]) throws {
        try perform(commands, coalescingKey: nil, coalescing: false)
    }

    private func perform(
        _ commands: [ShotsCommand],
        coalescingKey key: ShotsCoalescingKey?,
        coalescing: Bool,
        restorePlan: RestorePlan? = nil,
        beforeCommit: () throws -> Void = {},
        rollbackPlan: (() throws -> Void)? = nil,
        checkpointPlan: PlanCheckpoint? = nil
    ) throws {
        guard !isReadOnly else { throw ShotsEditingError.readOnly }
        guard !commands.isEmpty else { return }
        let before = document
        var candidate = before
        try apply(commands, to: &candidate)
        guard candidate != before || restorePlan != nil else { preview = []; return }
        let failures = ShotsValidation.problems(in: candidate, catalog: catalog).filter { $0.severity == .error }
        guard failures.isEmpty else { throw ShotsError.invalid(failures) }
        try beforeCommit()
        let snapshot = captureSnapshot()
        let hasSceneMutation = commands.contains { command in
            switch command {
            case .setPrompt, .setReference: false
            default: true
            }
        }
        if hasSceneMutation {
            // Compare mixed batches against the original with just the explicit reference edits applied.
            // A reference for a newly added shot has no counterpart in the original.
            var revisionBaseline = before
            for case let .setReference(id, reference) in commands {
                try? ShotsCommandApplication.apply(
                    .setReference(id, reference),
                    to: &revisionBaseline,
                    catalog: catalog
                )
            }
            for index in candidate.scenes.indices {
                let scene = candidate.scenes[index]
                if let previous = revisionBaseline.scenes.first(where: { $0.id == scene.id }) {
                    if previous != scene { candidate.scenes[index].revision = previous.revision + 1 }
                } else {
                    candidate.scenes[index].revision += 1
                }
            }
        }
        let now = ContinuousClock.now
        let joinsPrevious = coalescing && key != nil && lastEdit?.key == key
            && lastEdit.map { $0.time.duration(to: now) <= .milliseconds(800) } == true
        if !joinsPrevious {
            undoDocuments.append(HistoryEntry(
                document: before, restorePlan: restorePlan, checkpointPlan: checkpointPlan
            ))
            if undoDocuments.count > 200 { undoDocuments.removeFirst() }
        }
        lastEdit = key.map { ($0, now) }
        redoDocuments.removeAll()
        document = candidate
        preview = []
        reconcileSelection()
        scheduleSave()
        // With a companion file already written by `beforeCommit`, write shots.json now too, or undo this step.
        if let rollbackPlan { try writeDurably(restoring: snapshot, rollbackPlan: rollbackPlan) }
    }

    private func captureSnapshot() -> Snapshot {
        Snapshot(
            document: document, undo: undoDocuments, redo: redoDocuments, lastEdit: lastEdit, dirty: dirty,
            sceneID: currentSceneID, shotID: currentShotID, selection: selection, playhead: playheadIndex
        )
    }

    /// Writes shots.json now. If that fails, the step is taken back in memory and `rollbackPlan` puts the
    /// companion plan.json back; if that fails too, the two files may disagree and the error says so.
    private func writeDurably(restoring snapshot: Snapshot, rollbackPlan: () throws -> Void) throws {
        dirty = true
        do { try flush() } catch {
            document = snapshot.document
            undoDocuments = snapshot.undo
            redoDocuments = snapshot.redo
            lastEdit = snapshot.lastEdit
            currentSceneID = snapshot.sceneID
            currentShotID = snapshot.shotID
            selection = snapshot.selection
            playheadIndex = snapshot.playhead
            preview = []
            dirty = snapshot.dirty
            if snapshot.dirty { scheduleSave() }
            do { try rollbackPlan() } catch { throw ShotsEditingError.assetsAndRoutingMayDisagree }
            throw error
        }
    }

    private func apply(_ commands: [ShotsCommand], to candidate: inout ShotsDocument) throws {
        for command in commands {
            try ShotsCommandApplication.apply(command, to: &candidate, catalog: catalog)
        }
    }

    func run(_ command: ShotsCommand, coalescing: Bool = false) {
        do {
            try perform(command, coalescing: coalescing)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    func run(_ commands: [ShotsCommand]) {
        do {
            try perform(commands)
        } catch {
            onError?(error.localizedDescription)
        }
    }

    /// Counts undo and redo steps, so state kept beside the document (a production shot plan) can follow them.
    private(set) var historyRestores = 0

    func undo() {
        restoreHistory(undo: true)
    }

    func redo() {
        restoreHistory(undo: false)
    }

    private func restoreHistory(undo: Bool) {
        guard !isReadOnly, let entry = undo ? undoDocuments.last : redoDocuments.last else { return }
        // Leave both documents and the history position intact if the companion edit cannot be saved.
        let rollbackPlan: (() throws -> Void)?
        do {
            rollbackPlan = try entry.checkpointPlan?()
            try entry.restorePlan?(document, undo)
        } catch {
            onError?(error.localizedDescription)
            return
        }
        let snapshot = captureSnapshot()
        let reverse = HistoryEntry(
            document: document, restorePlan: entry.restorePlan, checkpointPlan: entry.checkpointPlan
        )
        if undo {
            undoDocuments.removeLast()
            redoDocuments.append(reverse)
        } else {
            redoDocuments.removeLast()
            undoDocuments.append(reverse)
        }
        document = entry.document
        historyDidChange()
        if let rollbackPlan {
            do {
                try writeDurably(restoring: snapshot, rollbackPlan: rollbackPlan)
            } catch {
                onError?(error.localizedDescription)
                return
            }
        }
        historyRestores += 1
    }

    func newID(_ prefix: String) -> String {
        PrevisIDs.make(prefix)
    }

    func flush() throws {
        saveTask?.cancel()
        saveTask = nil
        guard dirty, !isReadOnly, let saveURL else { return }
        try ShotsDocumentFile.save(document, to: saveURL)
        dirty = false
    }

    private func historyDidChange() {
        preview = []
        lastEdit = nil
        reconcileSelection()
        scheduleSave()
    }

    private func scheduleSave() {
        dirty = true
        saveTask?.cancel()
        guard saveURL != nil else { return }
        saveTask = Task { @MainActor [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
                try self?.flush()
            } catch is CancellationError {} catch {
                self?.onError?(error.localizedDescription)
            }
        }
    }

    private func reconcileSelection() {
        if !document.scenes.contains(where: { $0.id == currentSceneID }) {
            currentSceneID = document.scenes.first?.id
        }
        if currentScene?.shots.contains(where: { $0.id == currentShotID }) != true {
            currentShotID = currentScene?.shots.first?.id
        }
        playhead = min(max(0, playhead), max(0, (currentShot?.frameCount ?? 1) - 1))
        guard let scene = currentScene else { selection = .none; return }
        switch selection {
        case .none: break
        case .camera: if currentShot == nil { selection = .none }
        case let .entities(ids):
            let kept = ids.filter { id in scene.entities.contains { $0.id == id } }
            selection = kept.isEmpty ? .none : .entities(kept)
        case let .actorMark(entityID, markID):
            let take = scene.blocking.first { $0.id == currentShot?.blockingTakeID }
            let found = take?.tracks.first { $0.entityID == entityID }?.marks.contains { $0.id == markID }
            if found != true { selection = .none }
        case let .cameraMark(markID):
            if currentShot?.camera.marks.contains(where: { $0.id == markID }) != true { selection = .none }
        }
    }
}

enum ShotsCoalescingKey: Equatable {
    case placement(EntityID), formation(EntityID), label(EntityID), entityName(EntityID), lighting(SceneID)
    case frames(ShotID), editFrames(ShotID), canvas(ShotID), notes(ShotID), cameraRig(ShotID)
    case setPiece(EntityID), plate(PlateID), keyCanvas(ShotID), reference(ShotID), dialogue(ShotID)
    case actorMark(ShotID, EntityID, MarkID), cameraMark(ShotID, MarkID)
}

extension ShotsCommand {
    var coalescingKey: ShotsCoalescingKey? {
        switch self {
        case let .setPlacement(id, _): .placement(id)
        case let .setLabel(id, _): .label(id)
        case let .setFormation(id, _): .formation(id)
        case let .renameEntity(id, _): .entityName(id)
        case let .setLighting(id, _): .lighting(id)
        case let .setFrameCount(id, _): .frames(id)
        case let .setEditFrameCount(id, _): .editFrames(id)
        case let .setCanvas(id, _): .canvas(id)
        case let .setNotes(id, _): .notes(id)
        case let .setReference(id, _): .reference(id)
        case let .setDialogue(id, _): .dialogue(id)
        case let .setCameraRig(id, _, _, _): .cameraRig(id)
        case let .updateActorMark(shot, entity, mark): .actorMark(shot, entity, mark.id)
        case let .updateCameraMark(shot, mark): .cameraMark(shot, mark.id)
        case let .setSetPiece(id, _): .setPiece(id)
        case let .updatePlate(_, plate): .plate(plate.id)
        case let .setKeyCanvas(id, _): .keyCanvas(id)
        default: nil
        }
    }
}
