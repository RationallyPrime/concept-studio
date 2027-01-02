import ConceptCore
import CryptoKit
import Foundation
import PrevisCore

/// A save that was refused because something newer is there. It says what is there now, so the change can be made
/// again at once, and it keeps the words that weren't saved.
struct FilmConflict: LocalizedError {
    /// What the window was saving, kept so that the person can still choose it.
    struct Pending {
        let file: FilmFile
        let delta: JSONDelta
        let mine: String
        let saved: String
    }

    let place: FilmPlace
    /// What is there now and its version, as `ProductionProject.read` gives them.
    let current: FilmPart.Text
    let subject: String
    var pending: Pending?

    init(_ part: FilmPart, now current: FilmPart.Text, at place: FilmPlace) {
        self.current = current
        self.place = place
        subject = part.subject
    }

    fileprivate init(_ pending: Pending, now: JSONValue?, at place: FilmPlace) {
        self.pending = pending
        self.place = place
        subject = "This"
        current = FilmPart.Text(now?.pythonDumps() ?? "")
    }

    /// For Terminal and a connected AI app, which can act on the text and its version.
    var errorDescription: String? {
        "\(subject) has changed since you read it, in \(place.title). Nothing was saved. "
            + "The current revision is \(current.version) and it now holds:\n\(current.text)"
    }

    /// For the window, when there are no words to choose between.
    var plainMessage: String {
        "\(place.title) was changed outside this window a moment ago, so your change wasn’t saved. "
            + "You now see the newer version. Make your change again if you still want it."
    }
}

extension FilmTransaction {
    /// Makes the changes between `base` and `updated` on top of what is saved now, and nothing else. `base` is what
    /// the writer had read. Refused when one of those pieces has changed since.
    func merge<Value: Codable>(
        _ updated: Value, replacing base: Value, over current: Value?, in file: FilmFile, at place: FilmPlace
    ) throws -> Value {
        guard let current else {
            try write(FilmFile.json(updated), to: file)
            return updated
        }
        let mine = try JSONDelta(from: FilmFile.json(base), to: FilmFile.json(updated))
        let now = try FilmFile.json(current)
        let (value, conflicts) = mine.applied(to: now)
        guard conflicts.isEmpty, let value else {
            throw FilmConflict(mine.pending(conflicts, in: file, now: now), now: now, at: place)
        }
        let merged = try value.decode(Value.self)
        try write(value, to: file)
        return merged
    }

    /// For a file whose parts depend on each other. It is saved whole, or refused if anything in it is newer.
    func replace<Value: Codable & Equatable>(
        _ base: Value, with updated: Value, in file: FilmFile, at place: FilmPlace
    ) throws {
        if let current = try read(Value.self, from: file), current != base {
            let mine = try JSONDelta(from: FilmFile.json(base), to: FilmFile.json(updated))
            let now = try FilmFile.json(current)
            throw FilmConflict(mine.pending(mine.changes, in: file, now: now), now: now, at: place)
        }
        try write(FilmFile.json(updated), to: file)
    }
}

private extension JSONDelta.Change {
    /// Words someone wrote, and not a name or a setting that happens to be stored as text.
    var isWriting: Bool {
        guard let field = path.last else { return false }
        return [".writtenShot", ".description", ".text", ".direction", ".sound", ".music"].contains(field)
            || field.hasPrefix(".35.")
    }
}

private extension JSONDelta {
    func pending(_ conflicts: [Change], in file: FilmFile, now: JSONValue) -> FilmConflict.Pending {
        let texts = conflicts.filter(\.isWriting).compactMap { change in
            change.words.map { ($0.after, JSONDelta.value(at: change.path, in: now)?.stringValue ?? "") }
        }.filter { $0 != $1 }
        return .init(
            file: file, delta: self, mine: texts.map(\.0).joined(separator: "\n\n"),
            saved: texts.map(\.1).joined(separator: "\n\n")
        )
    }
}

extension ProductionProject {
    var history: FilmHistory {
        FilmHistory(film: directory)
    }

    func place(_ sceneID: SceneID, shot shotID: ShotID? = nil) -> FilmPlace {
        let scene = scenes.first { $0.id == sceneID }
        let shot = shotID.flatMap { id in scene?.shots.first { $0.id == id } }
        let title = [scene?.name ?? "A scene", shot?.name].compactMap(\.self).joined(separator: ", ")
        return FilmPlace(title: title, scene: sceneID, shot: shotID)
    }

    /// The person chose their own words over the newer ones. The newer ones are one Undo away.
    func keepMine(_ conflict: FilmConflict) throws {
        guard let pending = conflict.pending else { return }
        try requireWritable()
        try history.save(FilmChange(name: "Use my version", place: conflict.place)) { film in
            let value = try pending.delta.applied(to: film.json(pending.file), forced: true).value
            guard let value, (try? pending.file.check(value)) != nil else {
                throw StudioError.message("This no longer fits what is saved. Copy your text and add it by hand.")
            }
            try film.write(value, to: pending.file)
        }
    }
}
