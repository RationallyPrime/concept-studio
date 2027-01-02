import ConceptCore
import Foundation
import ShotsMedia

/// The one way to save what someone wrote or decided in a film, and the film's one Undo.
///
/// Each step is a file in the film's own `.conceptstudio/undo`, so Undo survives quitting and a crash. The step is
/// written before the film's files and renamed once they are in place. After a crash, a step that never got its final
/// name says what was under way, and the next save or opening finishes it.
///
/// The history only ever follows the film. If it is missing, full or damaged, the film still opens and saves.
struct FilmHistory {
    /// Older steps go first. Blockout's Undo had the same number before films had one of their own.
    static let maximumSteps = 200
    static let maximumBytes = 50_000_000
    /// Posted in this app after a film changes. The object is the film's folder path.
    static let changed = Notification.Name("is.conceptstudio.film-changed")

    enum Outcome {
        case nothing
        case moved(FilmStep)
        /// Something newer is where the step left off. The step is gone and the film is as it was.
        case changedSince(FilmStep)
        /// The step would bring back something that has been deleted. The step is gone and the film is as it was.
        case gone(FilmStep)
    }

    private enum State: String {
        case writing, done, undoing, undone, redoing
    }

    private struct Entry {
        let number: Int
        let state: State
        let url: URL
        let bytes: Int
    }

    private struct Edit {
        let file: FilmFile
        let original: Data?
        let value: JSONValue?
    }

    let film: URL

    init(film: URL) {
        self.film = film.resolvingSymlinksInPath().standardizedFileURL
    }

    /// Nil when a link stands in its place. Then the film has no history, like one whose history can’t be written.
    private var folder: URL? {
        ReferenceAssetCatalog.safeRelativeURL("\(ProjectAppState.folderName)/undo", base: film)
    }

    // MARK: Reading and saving

    /// What a file holds now, with anything the save under way has already changed. Nil when there is no file.
    func read<Value: Decodable>(_ type: Value.Type, from file: FilmFile) throws -> Value? {
        if let open = FilmTransaction.open, open.film == film { return try open.read(type, from: file) }
        return try FilmTransaction.data(at: file.url(in: film)).map { try JSONDecoder().decode(type, from: $0) }
    }

    /// Runs `body` with nobody else saving this film, then saves everything it wrote as one step. Without a `change`
    /// it is Studio's own bookkeeping, or a record nobody may take back, and Undo passes over it.
    func save<Result>(_ change: FilmChange?, _ body: (FilmTransaction) throws -> Result) throws -> Result {
        if let open = FilmTransaction.open, open.film == film { return try body(open) }
        let transaction = FilmTransaction(film: film)
        let result = try FolderLock.hold(film) {
            finishInterrupted()
            let result = try FilmTransaction.$open.withValue(transaction) { try body(transaction) }
            try commit(transaction, as: change)
            return result
        }
        if !transaction.writes.isEmpty { announce() }
        return result
    }

    private func commit(_ transaction: FilmTransaction, as change: FilmChange?) throws {
        var edits: [Edit] = [], parts: [FilmStep.Part] = [], readable = true
        for (file, value) in transaction.writes.sorted(by: { $0.key.path < $1.key.path }) {
            let original = transaction.originals[file] ?? nil
            let before = original.flatMap { try? FilmFile.json(reading: $0) }
            if original != nil, before == nil { readable = false }
            guard before != value || (original == nil) != (value == nil) else { continue }
            edits.append(Edit(file: file, original: original, value: value))
            parts.append(.init(path: file.path, delta: JSONDelta(from: before, to: value)))
        }
        guard !edits.isEmpty else { return }
        guard let change, readable else { return try write(edits) }

        let entries = entries()
        let app = change.author == .agent ? FilmChange.app : nil
        var step = FilmStep(
            name: change.name, author: change.author, app: app, place: change.place, date: Date(),
            joinKey: change.joining?.key, parts: parts
        )
        if let (last, joined) = joining(change, edits: edits, entries: entries) {
            guard !joined.isEmpty else {
                // Back to where the last step began, so there is nothing left to take back.
                try write(edits)
                try? FileManager.default.removeItem(at: last.url)
                return
            }
            step = FilmStep(
                name: change.name, author: change.author, app: app, place: change.place, date: step.date,
                joinKey: step.joinKey, replaces: last.number, parts: joined, lastSave: parts
            )
        }
        let pending = record(step, as: (entries.last?.number ?? 0) + 1)
        do { try write(edits) } catch {
            if let pending { try? FileManager.default.removeItem(at: pending.url) }
            throw error
        }
        if let pending { finish(pending, step) }
    }

    /// The last step and this one as a single change, when they belong together.
    private func joining(
        _ change: FilmChange, edits: [Edit], entries: [Entry]
    ) -> (last: Entry, parts: [FilmStep.Part])? {
        guard let joining = change.joining, joining.continues, let last = entries.last, last.state == .done,
              let step = read(last),
              step.joinKey == joining.key, step.author == change.author,
              abs(step.date.timeIntervalSinceNow) <= joining.within else { return nil }
        var values = Dictionary(uniqueKeysWithValues: edits.map { ($0.file.path, $0.value) })
        var parts: [FilmStep.Part] = []
        for path in Set(step.parts.map(\.path)).union(values.keys).sorted() {
            guard let file = FilmFile(path: path), let data = try? FilmTransaction.data(at: file.url(in: film)),
                  let now = try? FilmFile.json(reading: data) else { return nil }
            var before: JSONValue? = now
            if let part = step.parts.first(where: { $0.path == path }) {
                let undone = part.delta.applied(to: now, takingBack: true)
                guard undone.conflicts.isEmpty else { return nil }
                before = undone.value
            }
            let delta = JSONDelta(from: before, to: values.removeValue(forKey: path) ?? now)
            if !delta.isEmpty { parts.append(.init(path: path, delta: delta)) }
        }
        return (last, parts)
    }

    /// Writes all the files or none of them.
    private func write(_ edits: [Edit]) throws {
        var written: [Edit] = []
        do {
            for edit in edits {
                let url = try edit.file.url(in: film)
                if let value = edit.value {
                    try AtomicFile.write(edit.file.data(value), to: url)
                } else if edit.original != nil {
                    try FileManager.default.removeItem(at: url)
                }
                written.append(edit)
            }
        } catch {
            for edit in written {
                guard let url = try? edit.file.url(in: film) else { continue }
                if let original = edit.original { try? AtomicFile.write(original, to: url) } else {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            throw error
        }
    }

    // MARK: Undo and Redo

    /// What the next Undo and Redo would do.
    func latest() -> (undo: FilmStep?, redo: FilmStep?) {
        let entries = entries()
        return (
            entries.reversed().lazy.filter { $0.state == .done }.compactMap(read).first,
            entries.lazy.filter { $0.state == .undone }.compactMap(read).first
        )
    }

    func undo() throws -> Outcome {
        try move(takingBack: true)
    }

    func redo() throws -> Outcome {
        try move(takingBack: false)
    }

    /// Undo, but only when the last step did nothing else than turn `old` into `value` in `file`, and that is still
    /// what the film holds.
    func undo(_ value: JSONValue, to old: JSONValue, in file: FilmFile) throws -> Bool {
        let outcome = try move(takingBack: true) { step, edits in
            guard step.parts.count == 1, edits.count == 1, edits[0].file == file, edits[0].value == old,
                  let original = edits[0].original else { return false }
            return try FilmFile.json(reading: original) == value
        }
        guard case .moved = outcome else { return false }
        return true
    }

    /// `isExpected` is asked while nobody else can save. When it says no, the step stays and nothing happens.
    private func move(
        takingBack: Bool, only isExpected: ((FilmStep, [Edit]) throws -> Bool)? = nil
    ) throws -> Outcome {
        let outcome = try FolderLock.hold(film) {
            finishInterrupted()
            while let entry = next(takingBack: takingBack) {
                guard let step = read(entry),
                      let (edits, conflicts) = try edits(step.parts, takingBack: takingBack) else {
                    try FileManager.default.removeItem(at: entry.url)
                    continue
                }
                if let isExpected, try !conflicts.isEmpty || !isExpected(step, edits) { return Outcome.nothing }
                guard conflicts.isEmpty else {
                    try drop(entry, conflicts: conflicts, takingBack: takingBack)
                    return .changedSince(step)
                }
                guard try !bringsBackSomethingGone(edits) else {
                    let pieces = Dictionary(step.parts.map { ($0.path, $0.delta.changes) }) { $0 + $1 }
                    try drop(entry, conflicts: pieces, takingBack: takingBack)
                    return .gone(step)
                }
                let moving = try rename(entry, to: takingBack ? .undoing : .redoing)
                do { try write(edits) } catch {
                    _ = try? rename(moving, to: entry.state)
                    throw error
                }
                _ = try rename(moving, to: takingBack ? .undone : .done)
                // The film already held what this step leads to, so the person would see nothing happen.
                if edits.isEmpty { continue }
                return .moved(step)
            }
            return .nothing
        }
        if case .nothing = outcome { return outcome }
        announce()
        return outcome
    }

    private func bringsBackSomethingGone(_ edits: [Edit]) throws -> Bool {
        let after = FilmTransaction(film: film)
        for edit in edits {
            try after.write(edit.value, to: edit.file)
        }
        return try after.bringsBackSomethingGone()
    }

    private func next(takingBack: Bool) -> Entry? {
        let entries = entries()
        return takingBack ? entries.last { $0.state == .done } : entries.first { $0.state == .undone }
    }

    /// Nil when the step names a file, or would leave one, that Studio can't read.
    private func edits(
        _ parts: [FilmStep.Part], takingBack: Bool
    ) throws -> (edits: [Edit], conflicts: [String: [JSONDelta.Change]])? {
        var edits: [Edit] = [], conflicts: [String: [JSONDelta.Change]] = [:]
        for part in parts {
            guard let file = FilmFile(path: part.path) else { return nil }
            let original = try FilmTransaction.data(at: file.url(in: film))
            let now = original.flatMap { try? FilmFile.json(reading: $0) }
            let result = part.delta.applied(to: now, takingBack: takingBack)
            guard result.conflicts.isEmpty else { conflicts[part.path] = result.conflicts; continue }
            guard result.value != now else { continue }
            if let value = result.value, (try? file.check(value)) == nil { return nil }
            edits.append(Edit(file: file, original: original, value: result.value))
        }
        return (edits, conflicts)
    }

    /// The steps before it that changed the same piece can't be reached through it any more, so they go with it.
    /// The rest stay.
    private func drop(_ entry: Entry, conflicts: [String: [JSONDelta.Change]], takingBack: Bool) throws {
        try FileManager.default.removeItem(at: entry.url)
        let state: State = takingBack ? .done : .undone
        for other in entries() where other.state == state {
            guard let step = read(other),
                  let clash = try edits(step.parts, takingBack: takingBack)?.conflicts else { continue }
            let same = clash.contains { path, changes in
                changes.contains { change in conflicts[path]?.contains { $0.overlaps(change) } == true }
            }
            if same { try FileManager.default.removeItem(at: other.url) }
        }
    }

    // MARK: After a crash

    /// Finishes what another run of the app had begun. Costs one look at the folder when nothing was.
    func recover() {
        guard FilmTransaction.open?.film != film,
              entries().contains(where: { ![.done, .undone].contains($0.state) }) else { return }
        try? FolderLock.hold(film) { finishInterrupted() }
    }

    /// Whoever holds the lock is the only one saving, so a step without its final name was left by a crash.
    private func finishInterrupted() {
        for entry in entries() where ![.done, .undone].contains(entry.state) {
            let back = entry.state == .undoing
            guard let step = read(entry),
                  let (edits, conflicts) = try? edits(
                      entry.state == .writing ? step.lastSave ?? step.parts : step.parts, takingBack: back
                  ),
                  conflicts.isEmpty else {
                try? FileManager.default.removeItem(at: entry.url)
                continue
            }
            guard (try? write(edits)) != nil else { continue }
            if entry.state == .writing { finish(entry, step) } else {
                _ = try? rename(entry, to: back ? .undone : .done)
            }
        }
    }

    // MARK: The files

    private func entries() -> [Entry] {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .isRegularFileKey]
        let files = folder.flatMap {
            try? FileManager.default.contentsOfDirectory(at: $0, includingPropertiesForKeys: Array(keys))
        } ?? []
        return files.compactMap { url in
            let parts = url.lastPathComponent.split(separator: ".")
            guard parts.count == 3, parts[2] == "json", let number = Int(parts[0]),
                  let state = State(rawValue: String(parts[1])),
                  let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return Entry(number: number, state: state, url: url, bytes: values.fileSize ?? 0)
        }.sorted { $0.number < $1.number }
    }

    private func read(_ entry: Entry) -> FilmStep? {
        guard let data = try? Data(contentsOf: entry.url),
              let step = try? JSONDecoder().decode(FilmStep.self, from: data),
              step.version == FilmStep.currentVersion else { return nil }
        return step
    }

    private func name(_ number: Int, _ state: State) -> String {
        String(format: "%08d", number) + ".\(state.rawValue).json"
    }

    /// Nil when it can't be written. The film is saved all the same.
    private func record(_ step: FilmStep, as number: Int) -> Entry? {
        guard let url = folder?.appendingPathComponent(name(number, .writing)),
              let data = try? JSONEncoder().encode(step), (try? AtomicFile.write(data, to: url)) != nil
        else { return nil }
        return Entry(number: number, state: .writing, url: url, bytes: data.count)
    }

    private func rename(_ entry: Entry, to state: State) throws -> Entry {
        let target = entry.url.deletingLastPathComponent().appendingPathComponent(name(entry.number, state))
        try FileManager.default.moveItem(at: entry.url, to: target)
        return Entry(number: entry.number, state: state, url: target, bytes: entry.bytes)
    }

    /// A new step ends Redo, and the oldest steps make room for it.
    private func finish(_ entry: Entry, _ step: FilmStep) {
        let files = FileManager.default
        var kept: [Entry] = []
        for other in entries() where other.number != entry.number {
            if other.state == .undone || other.number == step.replaces { try? files.removeItem(at: other.url) } else {
                kept.append(other)
            }
        }
        guard let done = try? rename(entry, to: .done) else { return }
        kept.append(done)
        var bytes = kept.reduce(0) { $0 + $1.bytes }
        while kept.count > 1, kept.count > Self.maximumSteps || bytes > Self.maximumBytes {
            let oldest = kept.removeFirst()
            bytes -= oldest.bytes
            try? files.removeItem(at: oldest.url)
        }
    }

    private func announce() {
        NotificationCenter.default.post(name: Self.changed, object: film.path)
        OutsideEdit.announceIfOutside(film)
    }
}
