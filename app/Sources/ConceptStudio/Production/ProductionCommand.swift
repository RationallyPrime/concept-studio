import Foundation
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

    static func run(_ arguments: [String]) async throws -> String {
        if arguments == ["--help"] { return usage }
        guard arguments.count >= 2, !arguments[1].isEmpty else { throw StudioError.message(usage) }
        return try await withProject(at: arguments[1]) { try await execute(arguments, in: $0) }
    }

    /// Opens the production at `path` with the folder access Studio saved for it, and keeps that access for `body`.
    static func withProject<Result>(
        at path: String, recents: RecentProjects = RecentProjects(preferences: .standard),
        _ body: (ProductionProject) async throws -> Result
    ) async throws -> Result {
        try await withFolder(at: path, recents: recents) { try await body(ProductionProject.open(at: $0)) }
    }

    /// The same access for any folder Studio has opened, such as a training set.
    static func withFolder<Result>(
        at path: String, recents: RecentProjects, _ body: (URL) async throws -> Result
    ) async throws -> Result {
        let folder = URL(fileURLWithPath: path, isDirectory: true).standardizedFileURL
        let url = projectURL(folder, recents: recents)
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            return try await body(url)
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

    private static func execute(_ arguments: [String], in project: ProductionProject) async throws -> String {
        let rest = arguments.dropFirst(2)
        switch arguments[0] {
        case "inspect":
            let options = try Options(rest, values: ["--scene"])
            guard let id = options["--scene"] else {
                return try await ProductionInspection.json(ProductionInspection.project(project))
            }
            let scene = try project.editableScene(id)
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
            ), in: project)
        case "trim":
            return try await trim(Options(
                rest, values: ["--scene", "--placement", "--in-frame", "--out-frame-exclusive", "--revision"],
                flags: ["--dry-run"]
            ), in: project)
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
    private static func choose(_ options: Options, in project: ProductionProject) async throws -> String {
        let scene = try options.required("--scene")
        guard let take = try UUID(uuidString: options.required("--take")) else {
            throw StudioError.message("Use a take ID from production inspect.")
        }
        do {
            return try await report(project.chooseTake(
                take, shot: options.required("--shot"), scene: scene, version: options["--revision"],
                acceptMovedTrims: options.has("--accept-moved-trims"), save: !options.has("--dry-run")
            ), in: project)
        } catch let moved as MovedTrims {
            throw StudioError.message(
                moved.localizedDescription
                    + "\nAdd --accept-moved-trims to choose it, or --dry-run to see the resulting cut."
            )
        }
    }

    private static func trim(_ options: Options, in project: ProductionProject) async throws -> String {
        let scene = try options.required("--scene")
        guard let id = try UUID(uuidString: options.required("--placement")) else {
            throw StudioError.message("Use a placement ID from production inspect.")
        }
        guard let first = try Int(options.required("--in-frame")),
              let end = try Int(options.required("--out-frame-exclusive")) else {
            throw StudioError.message("Give both frames as whole numbers.")
        }
        return try await report(project.trimPlacement(
            id, scene: scene, from: first, upTo: end, version: options["--revision"],
            save: !options.has("--dry-run")
        ), in: project)
    }

    private static func export(_ options: Options, in project: ProductionProject) async throws -> String {
        let codec: SceneCodec
        switch options["--codec"] ?? "prores" {
        case "prores": codec = .proRes
        case "h264": codec = .h264
        default: throw StudioError.message(usage)
        }
        let scene = options["--scene"]
        guard scene != nil || options["--revision"] == nil else { throw StudioError.message(usage) }
        return try await project.exportMovie(
            scene: scene, codec: codec, subtitles: options.has("--subtitles"), version: options["--revision"],
            to: URL(fileURLWithPath: options.required("--out"), isDirectory: true)
        ).map(\.path).joined(separator: "\n")
    }

    private static func report(_ change: CutChange, in project: ProductionProject) async throws -> String {
        try await ProductionInspection.json(ProductionInspection.Change(
            saved: change.saved, previousRevision: change.previous.revision(), movedTrims: change.movedTrims,
            scene: ProductionInspection.scene(change.scene, edit: change.edit, in: project)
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
