import CryptoKit
import Foundation
import MCP

/// Lets an AI app on this Mac work on saved films over the Model Context Protocol. The app starts
/// `ConceptStudio mcp` and talks to it through standard input and output. Every change goes through
/// `ProductionCommand`, so an agent meets the same checks as Terminal and the window. Money is the open window's
/// business: see `WindowRequest`. Nothing in this process renders or spends.
@MainActor struct StudioConnector {
    let recents: RecentProjects
    var window = WindowLink.standardPath
    /// How long to wait for the window to answer, in place of each request's own limit.
    var patience: TimeInterval?

    nonisolated static let instructions = """
    ConceptStudio is a Mac app for directing generative films. These tools read and edit the saved cut of films the \
    director has opened in Studio.

    Start with list_films, then inspect_film, then inspect_scene for the scene you need. A shot has one or more takes, \
    and one of them is chosen. A placement is one use of a shot in the cut, with its own trim. Frames count from zero \
    and an out frame is excluded. A take's own frames differ from timeline frames, which are always 24 per second.

    Look at takes with view_take before comparing them. It returns still frames without sound, so do not judge \
    movement or performance from it as if you had watched the take.

    read_screenplay finds words in the film's script and shows which shots the director linked to them and where the \
    cut plays them. The same word can be on several lines, so use the passage ID and never assume the first match. \
    When nothing is linked, say so instead of guessing from names. After a rewrite, linksToReview has the links \
    whose words are in doubt. Links are confirmed in Studio, not here.

    Reading, choosing, trimming and exporting work with Studio closed. request_budget needs Studio open with the film. \
    It asks the director for an amount to spend on one task, in your words and your figure. They approve it once, in \
    Studio, and retries come out of it. You can't approve or raise it. Ask for what the whole task needs, and only \
    when the director wants paid work done.

    start_job starts a take, a RefPack, a picture, a voice line or a training run, and it spends the director's money. \
    Use dry_run first to see the most a job can cost and which GPUs can do it, then ask for a budget that leaves room \
    for retries. Studio holds back the most each job can cost and refuses one that no longer fits. A job runs in \
    Studio, one at a time, and can take many minutes: request_budget with the budget ID says when it ended, what it \
    cost and why it failed. Accepting a licence or terms, signing in, and deciding whether a film may go to a lab are \
    the director's. When a call says one is missing, tell them and wait.

    choose_take and trim_placement save at once and need the revision from inspect_scene. Use dry_run to show the \
    director the result first. If a call says the cut has changed, inspect the scene again before retrying.
    """

    func serve() async throws {
        let server = await makeServer()
        try await server.start(transport: StdioTransport())
        try await server.waitUntilFinished()
    }

    /// The tools as the Claude package lists them, each with the first sentence of its description.
    /// Packaging asks the app for this, so the two lists cannot differ.
    func packageTools() async throws -> String {
        let server = await makeServer()
        let client = Client(name: "packaging", version: StudioVersion.marketing)
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        try await client.connect(transport: clientSide)
        let tools = try await client.listTools().tools.map { tool in
            let sentence = (tool.description ?? "").split(separator: ". ").first.map(String.init) ?? ""
            return ["name": tool.name, "description": sentence.hasSuffix(".") ? sentence : sentence + "."]
        }
        await client.disconnect()
        await server.stop()
        return try ProductionInspection.json(tools)
    }

    func makeServer() async -> Server {
        let server = Server(
            info: Implementation(name: "conceptstudio", version: StudioVersion.marketing, title: "ConceptStudio"),
            instructions: Self.instructions
        )
        await addReading(to: server)
        await addScreenplay(to: server)
        await addEditing(to: server)
        await addBudget(to: server)
        await addJobs(to: server)
        return server
    }

    /// Registers a tool that refuses an argument it doesn't have. Dropping a misspelled one would do something else
    /// than asked, such as starting what was meant as a preview.
    func add<Arguments: Decodable & Sendable>(
        _ tool: Tool, to server: Server,
        _ handler: @escaping @MainActor @Sendable (Arguments, String?) async throws -> CallTool.Result
    ) async {
        await server.addTool(tool) { given, context in
            let known = tool.inputSchema.objectValue?["properties"]?.objectValue ?? [:]
            if let unknown = given.keys.sorted().first(where: { known[$0] == nil }) {
                throw StudioError.message("\(tool.name) has no argument called “\(unknown)”. Nothing was done.")
            }
            let arguments: Arguments
            do {
                arguments = try JSONDecoder().decode(Arguments.self, from: JSONEncoder().encode(given))
            } catch is DecodingError {
                throw StudioError.message(
                    "An argument of \(tool.name) is missing or has the wrong type. Nothing was done."
                )
            }
            return try await handler(arguments, context.clientInfo.map { $0.title ?? $0.name })
        }
    }

    private func addReading(to server: Server) async {
        await server.addTool(Tool(
            name: "list_films",
            description: "Lists the films this connector can open: productions recently opened in ConceptStudio.",
            title: "List films", annotations: [.readOnly, .closedWorld]
        )) { _, _ in try await .text(films()) }
        await server.addTool(Tool(
            name: "inspect_film",
            description: "Lists a film's scenes in story order, with how many shots have a chosen take.",
            inputSchema: Self.schema(["film": Self.film]),
            title: "Inspect film", annotations: [.readOnly, .closedWorld]
        ), arguments: ConnectorFilmArguments.self) { arguments, _ in
            try await .text(ProductionCommand.withProject(at: path(arguments.film)) {
                try ProductionInspection.json(ProductionInspection.overview($0))
            })
        }
        await server.addTool(Tool(
            name: "inspect_scene",
            description: "Shows a scene's shots, their takes and the cut in playback order, with the scene's revision.",
            inputSchema: Self.schema(["film": Self.film, "scene": Self.scene]),
            title: "Inspect scene", annotations: [.readOnly, .closedWorld]
        ), arguments: ConnectorSceneArguments.self) { arguments, _ in
            try await .text(run(["inspect", path(arguments.film), "--scene", arguments.scene]))
        }
        await server.addTool(Tool(
            name: "view_take",
            description: "Returns still frames from a delivered take: evenly spaced ones, or the frames you ask for.",
            inputSchema: Self.schema([
                "film": Self.film, "scene": Self.scene, "shot": Self.shot, "take": Self.take,
                "frames": [
                    "type": "array", "items": ["type": "integer", "minimum": 0],
                    "maxItems": .int(TakeStills.limit),
                    "description": "Frame numbers in the take, counted from zero. Leave out for evenly spaced frames.",
                ],
            ], optional: ["frames"]),
            title: "View take", annotations: [.readOnly, .closedWorld]
        ), arguments: ConnectorViewArguments.self) { arguments, _ in try await view(arguments) }
        await server.addTool(Tool(
            name: "render_costs",
            description: "Lists the saved cost estimate of every render attempt in a film, in US dollars.",
            inputSchema: Self.schema(["film": Self.film]),
            title: "Render costs", annotations: [.readOnly, .closedWorld]
        ), arguments: ConnectorFilmArguments.self) { arguments, _ in
            try await .text(run(["spend", path(arguments.film)]))
        }
    }

    private func addScreenplay(to server: Server) async {
        await server.addTool(Tool(
            name: "read_screenplay",
            description: "Reads the film's screenplay with the shots linked to it, their chosen takes and where the "
                + "cut plays them. With only a film it lists the scene headings. Otherwise give one of find, passage, "
                + "heading, scene (with or without shot) or whole_script.",
            inputSchema: Self.schema([
                "film": Self.film, "scene": Self.scene, "shot": Self.shot,
                "find": ["type": "string", "description": "Words to look for. Every place they appear is returned."],
                "passage": ["type": "string", "description": "A passage ID. It stops working if the script changes."],
                "heading": ["type": "string", "description": "A scene heading's ID, for everything under it."],
                "whole_script": [
                    "type": "boolean",
                    "description": "Return every passage. It is long.",
                ],
                "nearby": [
                    "type": "integer", "minimum": 0, "maximum": 20,
                    "description": "How many passages to show before and after each one found. 2 unless you say.",
                ],
            ], optional: ["scene", "shot", "find", "passage", "heading", "whole_script", "nearby"]),
            title: "Read screenplay", annotations: [.readOnly, .closedWorld]
        ), arguments: ConnectorScriptArguments.self) { arguments, _ in
            try await .text(run(["script", path(arguments.film)] + arguments.options))
        }
    }

    private func addEditing(to server: Server) async {
        await server.addTool(Tool(
            name: "choose_take",
            description: "Chooses a delivered take for a shot. Every placement of that shot then plays it. "
                + "When existing trims would move, it lists them and saves nothing until accept_moved_trims is true.",
            inputSchema: Self.schema([
                "film": Self.film, "scene": Self.scene, "shot": Self.shot, "take": Self.take,
                "revision": Self.revision, "dry_run": Self.dryRun,
                "accept_moved_trims": ["type": "boolean", "description": "Let existing trims move to the new take."],
            ], optional: ["dry_run", "accept_moved_trims"]),
            title: "Choose take", annotations: [.destructive, .idempotent, .closedWorld]
        ), arguments: ConnectorChooseArguments.self) { arguments, _ in
            try await .text(run(
                ["choose", path(arguments.film), "--scene", arguments.scene, "--shot", arguments.shot]
                    + ["--take", arguments.take, "--revision", arguments.revision],
                flags: ["--dry-run": arguments.dryRun, "--accept-moved-trims": arguments.acceptMovedTrims]
            ))
        }
        await server.addTool(Tool(
            name: "trim_placement",
            description: "Sets which of its take's frames one placement plays.",
            inputSchema: Self.schema([
                "film": Self.film, "scene": Self.scene,
                "placement": ["type": "string", "description": "A placement ID from inspect_scene."],
                "in_frame": ["type": "integer", "minimum": 0, "description": "First frame played."],
                "out_frame_exclusive": ["type": "integer", "description": "The frame after the last one played."],
                "revision": Self.revision, "dry_run": Self.dryRun,
            ], optional: ["dry_run"]),
            title: "Trim placement", annotations: [.destructive, .idempotent, .closedWorld]
        ), arguments: ConnectorTrimArguments.self) { arguments, _ in
            try await .text(run(
                ["trim", path(arguments.film), "--scene", arguments.scene, "--placement", arguments.placement]
                    + ["--in-frame", String(arguments.inFrame), "--out-frame-exclusive", String(arguments.outFrame)]
                    + ["--revision", arguments.revision],
                flags: ["--dry-run": arguments.dryRun]
            ))
        }
        await server.addTool(Tool(
            name: "export_movie",
            description: "Writes a scene, or the whole film when scene is left out, as a new movie in the film's "
                + "Exports folder. Long films can take several minutes.",
            inputSchema: Self.schema([
                "film": Self.film, "scene": Self.scene,
                "codec": ["type": "string", "enum": ["h264", "prores"], "description": "h264 unless you say prores."],
                "subtitles": ["type": "boolean", "description": "Also write the spoken lines as an .srt file."],
            ], optional: ["scene", "codec", "subtitles"]),
            title: "Export movie", annotations: [.nonDestructive, .closedWorld]
        ), arguments: ConnectorExportArguments.self) { arguments, _ in try await export(arguments) }
    }
}

// MARK: - What the tools do

extension StudioConnector {
    func path(_ film: String) throws -> String {
        guard let entry = recents.entries.first(where: { Self.id(for: $0.path) == film }) else {
            throw StudioError.message(
                "Use a film ID from list_films. If it is missing there, ask the director to open it in ConceptStudio."
            )
        }
        return entry.path
    }

    func films() async throws -> String {
        var list = ConnectorFilmList()
        for entry in recents.entries {
            do {
                let name = try await ProductionCommand.withProject(at: entry.path) { $0.name }
                list.films.append(.init(film: Self.id(for: entry.path), name: name, lastOpened: entry.lastOpened))
            } catch {
                // Adapters share the recent list with films, so this is not always a problem worth reporting.
                list.otherRecentProjects += 1
            }
        }
        return try ProductionInspection.json(list)
    }

    /// Error messages name Terminal's options. The tool arguments have the same names with underscores.
    func run(_ arguments: [String], flags: [String: Bool?] = [:]) async throws -> String {
        let chosen = flags.filter { $0.value == true }.keys.sorted()
        do {
            return try await ProductionCommand.run(arguments + chosen, by: .agent)
        } catch let StudioError.message(text) {
            throw StudioError.message(text.replacing(/--([a-z]+(?:-[a-z]+)*)/) {
                $0.output.1 == "all" ? "whole_script" : $0.output.1.replacing("-", with: "_")
            })
        }
    }

    func view(_ arguments: ConnectorViewArguments) async throws -> CallTool.Result {
        guard let take = UUID(uuidString: arguments.take) else {
            throw StudioError.message("Use a take ID from inspect_scene.")
        }
        let stills = try await ProductionCommand.withProject(at: path(arguments.film)) { project in
            try await TakeStills.read(
                project, sceneID: arguments.scene, shotID: arguments.shot, takeID: take, frames: arguments.frames
            )
        }
        var content: [ContentBlock] = [.text("The take has \(stills.frameCount) frames, numbered from 0.")]
        for still in stills.stills {
            content.append(.text("Frame \(still.frame)"))
            content.append(.image(still.jpeg, mimeType: "image/jpeg"))
        }
        return CallTool.Result(content: content)
    }

    func export(_ arguments: ConnectorExportArguments) async throws -> CallTool.Result {
        let film = try path(arguments.film)
        let folder = try await ProductionCommand.withProject(at: film) { project in
            try project.requireWritable()
            let folder = project.directory.appendingPathComponent("Exports", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder.path
        }
        let scene = arguments.scene.map { ["--scene", $0] } ?? []
        let written = try await run(
            ["export", film, "--out", folder, "--codec", arguments.codec ?? "h264"] + scene,
            flags: ["--subtitles": arguments.subtitles]
        )
        let names = written.split(separator: "\n")
            .map { "Exports/" + URL(fileURLWithPath: String($0)).lastPathComponent }
        return .text("Written in the film's folder:\n" + names.joined(separator: "\n"))
    }
}

private struct ConnectorFilmList: Encodable {
    struct Film: Encodable {
        let film: String
        let name: String
        let lastOpened: Date?
    }

    var films: [Film] = []
    /// Recent adapters, and films whose folder has moved or can no longer be opened.
    var otherRecentProjects = 0
}

extension StudioConnector {
    /// Names a film without giving away where it is on the Mac.
    nonisolated static func id(for path: String) -> String {
        "film-" + SHA256.hash(data: Data(path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
