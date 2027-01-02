import Foundation
import PrevisCore

/// A film scene's Blockout on disk, for the editor that has it open. Each save is a step of the film's Undo.
struct FilmBlockout {
    /// An edit on screen that waits for the gesture to end before it is saved.
    struct Waiting {
        let key: ShotsCoalescingKey
        let change: FilmChange
    }

    let history: FilmHistory
    let scene: SceneID
    /// What the file held when this editor last read or wrote it.
    private var saved: ShotsDocument

    /// Nil for the Blockout of an adapter project, which keeps its Undo in memory.
    init?(at url: URL?, holding document: ShotsDocument) {
        guard let url, let found = FilmFile.blockout(at: url) else { return nil }
        history = FilmHistory(film: found.film)
        scene = found.scene
        saved = document
    }

    /// Saves the document and whatever `alongside` saves as one step, or nothing at all.
    mutating func save(_ document: ShotsDocument, as change: FilmChange, alongside: () throws -> Void = {}) throws {
        let base = saved
        try history.save(change) { film in
            try alongside()
            if document != base {
                try film.replace(base, with: document, in: .blockout(scene), at: change.place)
            }
        }
        saved = document
    }

    /// Nil when nothing readable is there, so the editor keeps what it has.
    mutating func read() -> ShotsDocument? {
        guard let loaded = try? ShotsDocumentFile.load(
            from: FilmFile.blockout(scene).url(in: history.film), recoverUnreadable: false
        ), !loaded.readOnly, !loaded.document.scenes.isEmpty else { return nil }
        saved = loaded.document
        return saved
    }

    /// `commands` decide the name. A shot's name comes from whichever document has it.
    func change(_ commands: [ShotsCommand], named name: String?, from old: ShotsDocument, to new: ShotsDocument)
        -> FilmChange {
        let step = commands.first?.step
        let shots = (new.scenes + old.scenes).flatMap(\.shots)
        let shot = step?.shot.flatMap { id in shots.first { $0.id == id } }
        let title = [new.scenes.first?.name, shot?.name].compactMap(\.self).joined(separator: ", ")
        return FilmChange(
            name: name ?? step?.name ?? "Change Blockout",
            place: FilmPlace(title: title, scene: scene, shot: shot?.id)
        )
    }
}
