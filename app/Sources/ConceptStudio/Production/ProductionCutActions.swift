import Foundation
import PrevisCore
import ShotsMedia

/// A change to a scene's cut, saved or only previewed.
struct CutChange {
    let scene: PrevisScene
    let previous: SceneEdit
    let edit: SceneEdit
    let movedTrims: [String]
    let saved: Bool
}

/// A new take moves existing trims, and nobody has agreed to that yet. Each caller says how to agree.
struct MovedTrims: LocalizedError {
    let trims: [String]

    var errorDescription: String? {
        "Choosing this take moves these trims:\n" + trims.joined(separator: "\n")
    }
}

/// Choosing, trimming and exporting without the window. Terminal and a connected AI app both call these, so they meet
/// the same checks. `version` is the cut the caller read. A nil one skips that check.
extension ProductionProject {
    func editableScene(_ id: SceneID) throws -> PrevisScene {
        try requireNotBroken(id)
        guard let scene = scenes.first(where: { $0.id == id }) else {
            throw StudioError.message("There is no scene with the ID “\(id)” in this film.")
        }
        return scene
    }

    func requireTake(_ id: UUID, shot: ShotID, in scene: SceneID) throws {
        _ = try editableScene(scene)
        guard try takeIDs(sceneID: scene, shotID: shot).contains(id) else {
            throw StudioError.message("There is no take with that ID in this shot.")
        }
    }

    private func requireCut(_ version: String?, is edit: SceneEdit, of scene: PrevisScene) throws {
        guard let version, try version != edit.revision() else { return }
        throw try FilmConflict(.cut(scene.id), now: FilmPart.text(of: edit), at: place(scene.id))
    }

    func chooseTake(
        _ take: UUID, shot: ShotID, scene: SceneID, version: String?, acceptMovedTrims: Bool, save: Bool,
        by author: FilmChange.Author = .person
    ) async throws -> CutChange {
        let scene = try editableScene(scene)
        let choice = try await prepareChoice(sceneID: scene.id, shotID: shot, takeID: take)
        try requireCut(version, is: choice.original, of: scene)
        if save {
            guard choice.affected.isEmpty || acceptMovedTrims else { throw MovedTrims(trims: choice.affected) }
            try requireWritableScene(scene.id)
            try commitChoice(choice, by: author)
        }
        return CutChange(
            scene: scene, previous: choice.original, edit: choice.proposed, movedTrims: choice.affected, saved: save
        )
    }

    /// The same check and save as the editor's trim fields, which show the last frame included. `end` is the frame
    /// after the last one played.
    func trimPlacement(
        _ id: UUID, scene: SceneID, from first: Int, upTo end: Int, version: String?, save: Bool,
        by author: FilmChange.Author = .person
    ) async throws -> CutChange {
        let scene = try editableScene(scene)
        let edit = try edit(for: scene.id)
        try requireCut(version, is: edit, of: scene)
        let cut = try await resolveCut(scene: scene, edit: edit)
        guard let item = cut.placements.first(where: { $0.id == id }) else {
            throw StudioError.message("This scene's cut has no placement with that ID.")
        }
        guard item.url != nil else {
            throw StudioError.message("This placement has no movie to trim. " + (item.issue ?? ""))
        }
        var updated = edit
        try updated.trim(id, first: first, last: end - 1, frameCount: item.frameCount)
        if save {
            try requireWritableScene(scene.id)
            try saveEdit(
                updated, replacing: edit, for: scene.id, as: "Trim",
                shot: updated.placements.first { $0.placementID == id }?.shotID, by: author
            )
        }
        return CutChange(scene: scene, previous: edit, edit: updated, movedTrims: [], saved: save)
    }

    /// Writes a scene, or the whole film, into `folder`. Returns the movie and then its subtitle file.
    func exportMovie(
        scene id: SceneID?, codec: SceneCodec, subtitles: Bool, version: String?, to folder: URL
    ) async throws -> [URL] {
        guard let id else {
            return try await exportWholeFilm(codec: codec, subtitles: subtitles, to: folder)
        }
        let scene = try editableScene(id)
        let edit = try edit(for: scene.id)
        try requireCut(version, is: edit, of: scene)
        let cut = try await resolveCut(scene: scene, edit: edit)
        try SceneExport.validate(cut, mode: .movie, allowGaps: false)
        let lines = try subtitles ? spokenLines(in: scene, edit: edit).lines : [:]
        guard !subtitles || !SceneSubtitles(cut, lines: lines).cues.isEmpty else {
            throw StudioError.message("Nobody speaks in this cut, so there are no subtitles. Ask for the movie alone.")
        }
        let mix = try await SceneLoudness.measure(cut, target: edit.loudness ?? .noChange)
        let output = try await SceneExport.write(
            cut, mode: .movie, codec: codec, gainDB: mix.gainDB, allowGaps: false, lines: lines, to: folder
        )
        return lines.isEmpty ? [output] : [output, SceneSubtitles.url(beside: output)]
    }

    /// A scene that cannot be in the film stops the export, because nobody is there to read a notice.
    private func exportWholeFilm(codec: SceneCodec, subtitles: Bool, to folder: URL) async throws -> [URL] {
        let film = try await resolveFilm()
        guard film.leftOut.isEmpty else {
            throw StudioError.message(
                "These scenes are not in the film:\n" + film.leftOut.map { "\($0.name): \($0.reason)" }
                    .joined(separator: "\n") + "\nFinish them, or export single scenes."
            )
        }
        guard try !subtitles || !SceneSubtitles(film.cut, lines: spokenLines(in: film)).cues.isEmpty else {
            throw StudioError.message("Nobody speaks in this film, so there are no subtitles. Ask for the movie alone.")
        }
        let output = try await export(film, codec: codec, subtitles: subtitles, to: folder)
        return subtitles ? [output, SceneSubtitles.url(beside: output)] : [output]
    }
}
