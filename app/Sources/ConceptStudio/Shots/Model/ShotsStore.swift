import Foundation
import Observation
import PrevisCore
import ShotsMedia

enum ShotsEditingError: Error, LocalizedError {
    case readOnly
    case finishCurrentEdit
    case missing(String)
    case duplicate(String)

    var errorDescription: String? {
        switch self {
        case .readOnly: "This Shots file is open read-only: it needs a newer version of ConceptStudio, "
            + "or it could not be read. It has been left as it is."
        case .finishCurrentEdit: "Finish or cancel the current edit before adding an entity or mark."
        case let .missing(name): "The \(name) is no longer in this project. Select it again and retry."
        case let .duplicate(id): "The identifier \(id) is already in this project. Create a new item instead."
        }
    }
}

@MainActor @Observable
final class ShotsStore: StudioUndoTarget {
    /// What a new shot starts with. The film is asked each time, so its latest choice counts, also after Undo.
    struct NewShot {
        var model = ShotRenderModel.h3
        /// The film's shape. Nil outside a production.
        var canvas: ShotCanvas?
    }

    @ObservationIgnored var newShot: @MainActor () -> NewShot = { NewShot() }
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
    var onError: (@MainActor (any Error) -> Void)?
    /// Where the project keeps its plate images (`Shots/Plates`); nil when the store has no project folder.
    var plateFolder: URL?
    var audioDirectory: URL? {
        saveURL.map { ScratchAudio.folder(beside: $0) }
    }

    @ObservationIgnored var scratchImports: [UUID: Task<Void, Never>] = [:]
    @ObservationIgnored let saveURL: URL?
    /// Set when this is a scene of a film. Saves and Undo then go through the film's own history, and the documents
    /// below stay empty.
    @ObservationIgnored private var film: FilmBlockout?
    private var waiting: FilmBlockout.Waiting?
    private var undoDocuments: [ShotsDocument] = []
    private var redoDocuments: [ShotsDocument] = []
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
        film = FilmBlockout(at: saveURL, holding: document)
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
        guard let film else { return !isReadOnly && !undoDocuments.isEmpty }
        return !isReadOnly && (waiting != nil || film.history.latest().undo != nil)
    }

    var canRedo: Bool {
        !isReadOnly && (film.map { $0.history.latest().redo != nil } ?? !redoDocuments.isEmpty)
    }

    var undoName: String? {
        unsavedEdit ?? film?.history.latest().undo?.name
    }

    var redoName: String? {
        film?.history.latest().redo?.name
    }

    /// The name of an edit on screen that hasn't been saved yet.
    var unsavedEdit: String? {
        waiting?.change.name
    }

    var hasUnsavedEdit: Bool {
        waiting != nil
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

    /// `alongside` saves what belongs to the same edit but lives beside the document, such as the shots' plans. In a
    /// film that is one step: either all of it is saved or none of it, and one Undo takes all of it back.
    func perform(
        _ command: ShotsCommand, coalescing: Bool = false, named name: String? = nil,
        alongside: (() throws -> Void)? = nil
    ) throws {
        try perform([command], key: command.coalescingKey, joins: coalescing, named: name, alongside: alongside)
    }

    func perform(_ commands: [ShotsCommand], named name: String? = nil, alongside: (() throws -> Void)? = nil) throws {
        try perform(commands, key: nil, joins: false, named: name, alongside: alongside)
    }

    /// `joins` when the edit goes on from the last one with the same key, as a drag or a held key does.
    private func perform(
        _ commands: [ShotsCommand], key: ShotsCoalescingKey?, joins: Bool, named name: String?,
        alongside: (() throws -> Void)?
    ) throws {
        guard !isReadOnly else { throw ShotsEditingError.readOnly }
        // A different edit ends the gesture before it, which then is a step of its own.
        if let waiting, !joins || waiting.key != key || alongside != nil { try flush() }
        let before = document
        let candidate = try edited(by: commands)
        guard candidate != before || alongside != nil else { preview = []; return }
        if film != nil {
            try saveToFilm(candidate, commands, key: key, joins: joins, named: name, alongside: alongside)
        } else {
            try alongside?()
            remember(before, key: key, joins: joins)
        }
        document = candidate
        preview = []
        reconcileSelection()
        if film == nil || waiting != nil { scheduleSave() }
        if alongside != nil { historyRestores += 1 }
    }

    /// Makes one step of everything `body` saves in the film, such as a new length and the plan that asked for it. An
    /// error that leaves `body` drops all of it. So `body` must not catch what a save throws, and the caller shows it.
    func together(
        named name: String, shot: ShotID, repeats: Bool = false, _ body: () throws -> Void
    ) throws {
        try flush()
        guard let film else { return try body() }
        var change = film.change([.renameShot(shot, name: "")], named: name, from: document, to: document)
        if repeats { change.joining = .init(key: "\(name) \(shot)", within: FilmChange.gesture) }
        do { try film.history.save(change) { _ in try body() } } catch {
            reload()
            throw error
        }
    }

    private func saveToFilm(
        _ candidate: ShotsDocument, _ commands: [ShotsCommand], key: ShotsCoalescingKey?, joins: Bool,
        named name: String?, alongside: (() throws -> Void)?
    ) throws {
        // A copy, because what `alongside` saves may look at this store while it runs.
        guard var film else { return }
        var change = film.change(commands, named: name, from: document, to: candidate)
        if let key, alongside == nil {
            change.joining = .init(key: "blockout \(key)", within: FilmChange.gesture, continues: joins)
            if joins {
                waiting = .init(key: key, change: change)
                return
            }
        }
        do {
            try film.save(candidate, as: change, alongside: alongside ?? {})
            self.film = film
        } catch {
            // What was saved alongside has already told its screen that it was.
            if error is FilmConflict || alongside != nil { reload() }
            throw error
        }
    }

    private func remember(_ before: ShotsDocument, key: ShotsCoalescingKey?, joins: Bool) {
        let now = ContinuousClock.now
        let joinsPrevious = joins && key != nil && lastEdit?.key == key
            && lastEdit.map { $0.time.duration(to: now) <= .milliseconds(800) } == true
        if !joinsPrevious {
            undoDocuments.append(before)
            if undoDocuments.count > 200 { undoDocuments.removeFirst() }
        }
        lastEdit = key.map { ($0, now) }
        redoDocuments.removeAll()
    }

    /// The document after these commands, checked and with its scenes' revisions moved on.
    private func edited(by commands: [ShotsCommand]) throws -> ShotsDocument {
        let before = document
        var candidate = before
        try apply(commands, to: &candidate)
        guard candidate != before else { return before }
        let failures = ShotsValidation.problems(in: candidate, catalog: catalog).filter { $0.severity == .error }
        guard failures.isEmpty else { throw ShotsError.invalid(failures) }
        let hasSceneMutation = commands.contains { command in
            switch command {
            case .setPrompt, .setReference: false
            default: true
            }
        }
        guard hasSceneMutation else { return candidate }
        // Compare mixed batches against the original with just the explicit reference edits applied.
        // A reference for a newly added shot has no counterpart in the original.
        var revisionBaseline = before
        for case let .setReference(id, reference) in commands {
            try? ShotsCommandApplication.apply(.setReference(id, reference), to: &revisionBaseline, catalog: catalog)
        }
        for index in candidate.scenes.indices {
            let scene = candidate.scenes[index]
            if let previous = revisionBaseline.scenes.first(where: { $0.id == scene.id }) {
                if previous != scene { candidate.scenes[index].revision = previous.revision + 1 }
            } else {
                candidate.scenes[index].revision += 1
            }
        }
        return candidate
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
            onError?(error)
        }
    }

    func run(_ commands: [ShotsCommand]) {
        do {
            try perform(commands)
        } catch {
            onError?(error)
        }
    }

    /// Counts undo, redo, edits made outside this editor and edits made to several plans at once, so state kept beside
    /// the document (a production shot plan) can follow them.
    private(set) var historyRestores = 0

    func undo() {
        restore(undo: true)
    }

    func redo() {
        restore(undo: false)
    }

    private func restore(undo: Bool) {
        guard !isReadOnly else { return }
        if let film {
            do {
                try flush()
                _ = try undo ? film.history.undo() : film.history.redo()
            } catch { onError?(error) }
            reload()
            return
        }
        guard let restored = undo ? undoDocuments.popLast() : redoDocuments.popLast() else { return }
        if undo { redoDocuments.append(document) } else { undoDocuments.append(document) }
        lastEdit = nil
        show(restored)
        scheduleSave()
    }

    /// Shows what the film holds now. An edit still waiting is saved first, or refused if something newer is there.
    func reload() {
        guard film != nil else { return }
        do { try flush() } catch { onError?(error) }
        if let saved = film?.read() { show(saved) }
    }

    private func show(_ restored: ShotsDocument) {
        document = restored
        preview = []
        reconcileSelection()
        historyRestores += 1
    }

    func newID(_ prefix: String) -> String {
        PrevisIDs.make(prefix)
    }

    func flush() throws {
        saveTask?.cancel()
        saveTask = nil
        if let waiting {
            // It leaves the queue first. If it is refused, the person gets to choose, and it must not come back.
            self.waiting = nil
            do { try film?.save(document, as: waiting.change) } catch {
                guard error is FilmConflict else { self.waiting = waiting; throw error }
                if let saved = film?.read() { show(saved) }
                throw error
            }
            return
        }
        guard film == nil, dirty, !isReadOnly, let saveURL else { return }
        try ShotsDocumentFile.save(document, to: saveURL)
        dirty = false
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
                self?.onError?(error)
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
