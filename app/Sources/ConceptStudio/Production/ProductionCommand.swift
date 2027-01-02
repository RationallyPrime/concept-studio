import Foundation
import PrevisCore
import ShotsMedia

/// Headless access to the saved edit. Uses the same cut, gap checks, mix and delivery as the window.
@MainActor enum ProductionCommand {
    nonisolated static let usage = """
    ConceptStudio production inspect PROJECT [--scene ID]
    ConceptStudio production choose PROJECT --scene ID --shot ID --take ID [--revision R] [--dry-run]
        [--accept-moved-trims]
    ConceptStudio production trim PROJECT --scene ID --placement ID --in-frame N --out-frame-exclusive M
        [--revision R] [--dry-run]
    ConceptStudio production export PROJECT --out FOLDER [--scene ID] [--codec prores|h264] [--subtitles] [--revision R]
    ConceptStudio production spend PROJECT
    ConceptStudio production script PROJECT [--find WORDS | --passage ID | --heading ID | --all] [--nearby N]
    ConceptStudio production script PROJECT --scene ID [--shot ID] [--nearby N]

    Inspect prints JSON with scene and shot IDs, takes, saved cost estimates and the cut in playback order.
    In scenes[], use id and revision from the scene, shots[].id and takes[].id for choose,
    and placements[].id for trim. Inspect with --scene to get just that scene.
    A repeated placement does not repeat the cost. An absent estimate means unmeasured.
    Each scene has a revision that names its saved cut. Add --revision R to choose, trim or export
    to stop if the cut has changed since that inspection.
    Choose selects a delivered take for a shot. Every placement of that shot then plays it. Trims move to
    the same moment in the new take. When any would move, choose lists them and waits for --accept-moved-trims.
    Trim sets which of the take's own frames one placement plays. Frames count from zero and M is excluded.
    Preview with --dry-run. Inspect movedTrims before saving. A saved change returns the new
    scene.revision for the next edit. A changed trim or take can make a finish stale.
    Example: ConceptStudio production inspect "$HOME/Movies/City Lights"
    Export writes one movie to an existing folder using the saved loudness target. Default is ProRes.
    Without --scene it writes the whole film, every scene's cut in story order. --revision needs --scene.
    Add --subtitles for an .srt file of the spoken lines beside it. Its path is printed on a second line.
    For the installed app, open the project in Studio once, then close it. Export inside the project folder.
    Spend prints the estimates saved with each attempt, as Render costs shows them in Studio. One job is one
    line however often its take is placed. Attempts still waiting in Studio's Compute queue are not listed.
    Script reads the film's Fountain screenplay and the links confirmed in Studio, and changes neither.
    On its own it lists the scene headings. --find gives every place the words appear, --heading one scene of
    the script, and --scene or --shot the passages linked to it. Each passage comes with its shots, their chosen
    takes, where the cut plays them and the approved performance of whoever says it. --nearby N sets how
    many passages to show on each side (0 to 20, default 2).
    A passage ID belongs to one version of the script and stops working when the file changes. Links follow their
    passage through a rewrite. Those left in doubt are listed with a reason and point nowhere.
    No command renders a take or spends anything.
    """

    /// `author` is who the film's Undo says made the change.
    static func run(_ arguments: [String], by author: FilmChange.Author = .person) async throws -> String {
        if arguments == ["--help"] { return usage }
        guard arguments.count >= 2, !arguments[1].isEmpty else { throw StudioError.message(usage) }
        return try await withProject(at: arguments[1]) { try await execute(arguments, in: $0, by: author) }
    }

    /// Opens the production at `path` with the folder access Studio saved for it, and keeps that access for `body`.
    static func withProject<Result>(
        at path: String, _ body: (ProductionProject) async throws -> Result
    ) async throws -> Result {
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let url = projectURL(folder, recents: RecentProjects(preferences: .standard))
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            return try await body(ProductionProject.open(at: url))
        } catch let error as CocoaError
            where error.code == .fileReadNoPermission || error.code == .fileWriteNoPermission {
            throw StudioError.message(
                "Open this project in ConceptStudio with File → Open project, then close it and try again. "
                    + "For export, choose an existing output folder inside the project."
            )
        }
    }

    /// Never follow a moved bookmark to a different project than the one named on the command line.
    static func projectURL(_ folder: URL, recents: RecentProjects) -> URL {
        guard let entry = recents.entries.first(where: { $0.path == folder.path }),
              let grant = try? ProjectBookmark.resolve(entry.bookmark),
              grant.url.standardizedFileURL.path == folder.path else { return folder }
        return grant.url
    }

    private static func execute(
        _ arguments: [String], in project: ProductionProject, by author: FilmChange.Author
    ) async throws -> String {
        let rest = arguments.dropFirst(2)
        switch arguments[0] {
        case "inspect":
            let options = try Options(rest, values: ["--scene"])
            guard let id = options["--scene"] else {
                return try await ProductionInspection.json(ProductionInspection.project(project))
            }
            let scene = try scene(id, in: project)
            return try await ProductionInspection.json(
                ProductionInspection.scene(scene, edit: project.edit(for: id), in: project)
            )
        case "spend":
            guard rest.isEmpty else { throw StudioError.message(usage) }
            return try ProductionInspection.json(ProductionInspection.spend(project))
        case "script":
            return try await script(Options(
                rest, values: ["--find", "--passage", "--heading", "--scene", "--shot", "--nearby"], flags: ["--all"]
            ), in: project)
        case "choose":
            return try await choose(Options(
                rest, values: ["--scene", "--shot", "--take", "--revision"],
                flags: ["--accept-moved-trims", "--dry-run"]
            ), in: project, by: author)
        case "trim":
            return try await trim(Options(
                rest, values: ["--scene", "--placement", "--in-frame", "--out-frame-exclusive", "--revision"],
                flags: ["--dry-run"]
            ), in: project, by: author)
        case "export":
            return try await export(Options(
                rest, values: ["--scene", "--out", "--codec", "--revision"], flags: ["--subtitles"]
            ), in: project)
        default: throw StudioError.message(usage)
        }
    }

    private static func script(_ options: Options, in project: ProductionProject) async throws -> String {
        var asked: [ScreenplayQuery] = []
        if let words = options["--find"] { asked.append(.find(words)) }
        if let id = options["--passage"] { asked.append(.passage(id)) }
        if let id = options["--heading"] { asked.append(.heading(id)) }
        if options.has("--all") { asked.append(.everything) }
        if let scene = options["--scene"] {
            asked.append(options["--shot"].map { .shot($0, in: scene) } ?? .scene(scene))
        } else if options["--shot"] != nil {
            throw StudioError.message("Add --scene with the ID of the scene the shot is in.")
        }
        guard asked.count <= 1 else {
            throw StudioError.message("Ask one thing at a time: --find, --passage, --heading, --scene or --all.")
        }
        guard let nearby = Int(options["--nearby"] ?? "2"), 0 ... 20 ~= nearby else {
            throw StudioError.message("Give --nearby a whole number from 0 to 20.")
        }
        return try await ProductionInspection.json(project.answer(asked.first ?? .outline, nearby: nearby))
    }

    /// The app asks before a new take moves existing trims. Here the caller confirms with a flag instead.
    private static func choose(
        _ options: Options, in project: ProductionProject, by author: FilmChange.Author
    ) async throws -> String {
        let scene = try scene(options.required("--scene"), in: project)
        guard let take = try UUID(uuidString: options.required("--take")) else {
            throw StudioError.message("Use a take ID from production inspect.")
        }
        let choice = try await project.prepareChoice(
            sceneID: scene.id, shotID: options.required("--shot"), takeID: take
        )
        try require(options["--revision"], names: choice.original, of: scene, in: project)
        let save = !options.has("--dry-run")
        if save {
            guard choice.affected.isEmpty || options.has("--accept-moved-trims") else {
                throw StudioError.message(
                    "Choosing this take moves these trims:\n" + choice.affected.joined(separator: "\n")
                        + "\nAdd --accept-moved-trims to choose it, or --dry-run to see the resulting cut."
                )
            }
            try project.requireWritableScene(scene.id)
            try project.commitChoice(choice, by: author)
        }
        return try await report(
            scene, from: choice.original, to: choice.proposed, movedTrims: choice.affected, saved: save, in: project
        )
    }

    /// The same check and save as the editor's trim fields, which show the last frame included.
    private static func trim(
        _ options: Options, in project: ProductionProject, by author: FilmChange.Author
    ) async throws -> String {
        let scene = try scene(options.required("--scene"), in: project)
        guard let id = try UUID(uuidString: options.required("--placement")) else {
            throw StudioError.message("Use a placement ID from production inspect.")
        }
        guard let first = try Int(options.required("--in-frame")),
              let end = try Int(options.required("--out-frame-exclusive")) else {
            throw StudioError.message("Give both frames as whole numbers.")
        }
        let edit = try project.edit(for: scene.id)
        try require(options["--revision"], names: edit, of: scene, in: project)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        guard let item = cut.placements.first(where: { $0.id == id }) else {
            throw StudioError.message("Use a placement ID from production inspect.")
        }
        guard item.url != nil else {
            throw StudioError.message("This placement has no movie to trim. " + (item.issue ?? ""))
        }
        var updated = edit
        try updated.trim(id, first: first, last: end - 1, frameCount: item.frameCount)
        let save = !options.has("--dry-run")
        if save {
            try project.requireWritableScene(scene.id)
            try project.saveEdit(
                updated, replacing: edit, for: scene.id, as: "Trim",
                shot: updated.placements.first { $0.placementID == id }?.shotID, by: author
            )
        }
        return try await report(scene, from: edit, to: updated, movedTrims: [], saved: save, in: project)
    }

    private static func export(_ options: Options, in project: ProductionProject) async throws -> String {
        let codec: SceneCodec
        switch options["--codec"] ?? "prores" {
        case "prores": codec = .proRes
        case "h264": codec = .h264
        default: throw StudioError.message(usage)
        }
        let folder = try options.required("--out")
        guard let id = options["--scene"] else {
            guard options["--revision"] == nil else { throw StudioError.message(usage) }
            return try await exportFilm(options, codec: codec, to: folder, in: project)
        }
        let scene = try scene(id, in: project)
        let edit = try project.edit(for: scene.id)
        try require(options["--revision"], names: edit, of: scene, in: project)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        try SceneExport.validate(cut, mode: .movie, allowGaps: false)
        let lines = try options.has("--subtitles") ? project.spokenLines(in: scene, edit: edit).lines : [:]
        guard !options.has("--subtitles") || !SceneSubtitles(cut, lines: lines).cues.isEmpty else {
            throw StudioError.message("Nobody speaks in this cut, so there are no subtitles. Leave out --subtitles.")
        }
        let mix = try await SceneLoudness.measure(cut, target: edit.loudness ?? .noChange)
        let output = try await SceneExport.write(
            cut, mode: .movie, codec: codec, gainDB: mix.gainDB, allowGaps: false, lines: lines,
            to: URL(fileURLWithPath: folder, isDirectory: true)
        )
        return lines.isEmpty ? output.path : output.path + "\n" + SceneSubtitles.url(beside: output).path
    }

    /// A scene that cannot be in the film stops the command, because nobody is there to read a notice.
    private static func exportFilm(
        _ options: Options, codec: SceneCodec, to folder: String, in project: ProductionProject
    ) async throws -> String {
        let film = try await project.resolveFilm()
        guard film.leftOut.isEmpty else {
            throw StudioError.message(
                "These scenes are not in the film:\n" + film.leftOut.map { "\($0.name): \($0.reason)" }
                    .joined(separator: "\n") + "\nFinish them, or export single scenes with --scene."
            )
        }
        let subtitles = options.has("--subtitles")
        guard try !subtitles || !SceneSubtitles(film.cut, lines: project.spokenLines(in: film)).cues.isEmpty else {
            throw StudioError.message("Nobody speaks in this film, so there are no subtitles. Leave out --subtitles.")
        }
        let output = try await project.export(
            film, codec: codec, subtitles: subtitles, to: URL(fileURLWithPath: folder, isDirectory: true)
        )
        return subtitles ? output.path + "\n" + SceneSubtitles.url(beside: output).path : output.path
    }

    private static func scene(_ id: String, in project: ProductionProject) throws -> PrevisScene {
        try project.requireNotBroken(id)
        guard let scene = project.scenes.first(where: { $0.id == id }) else {
            throw StudioError.message("Use a scene ID from production inspect.")
        }
        return scene
    }

    private static func require(
        _ revision: String?, names edit: SceneEdit, of scene: PrevisScene, in project: ProductionProject
    ) throws {
        guard let revision, try revision != edit.revision() else { return }
        throw try FilmConflict(.cut(scene.id), now: FilmPart.text(of: edit), at: project.place(scene.id))
    }

    private static func report(
        _ scene: PrevisScene, from original: SceneEdit, to edit: SceneEdit, movedTrims: [String], saved: Bool,
        in project: ProductionProject
    ) async throws -> String {
        try await ProductionInspection.json(ProductionInspection.Change(
            saved: saved, previousRevision: original.revision(), movedTrims: movedTrims,
            scene: ProductionInspection.scene(scene, edit: edit, in: project)
        ))
    }

    /// `--name value` pairs and bare flags after the project folder, in any order, each at most once.
    private struct Options {
        private var values: [String: String] = [:]
        private var flags: Set<String> = []

        init(
            _ arguments: ArraySlice<String>,
            values allowed: Set<String>,
            flags allowedFlags: Set<String> = []
        ) throws {
            var rest = arguments
            while let name = rest.popFirst() {
                if allowedFlags.contains(name), flags.insert(name).inserted { continue }
                guard allowed.contains(name), values[name] == nil, let value = rest.popFirst(), !value.isEmpty else {
                    throw StudioError.message(ProductionCommand.usage)
                }
                values[name] = value
            }
        }

        subscript(name: String) -> String? {
            values[name]
        }

        func has(_ flag: String) -> Bool {
            flags.contains(flag)
        }

        func required(_ name: String) throws -> String {
            guard let value = values[name] else { throw StudioError.message(ProductionCommand.usage) }
            return value
        }
    }
}
