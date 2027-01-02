import CryptoKit
import Foundation
import MCP

/// Lets an AI app on this Mac work on saved films and training sets over the Model Context Protocol. The app starts
/// `ConceptStudio mcp` and talks to it through standard input and output. Changes are saved with the functions the
/// window uses, so an agent meets the same checks. Money is the open window's business: see `WindowRequest`. Nothing in
/// this process renders or spends.
@MainActor struct StudioConnector {
    let recents: RecentProjects
    var window = WindowLink.standardPath
    /// How long to wait for the window to answer, in place of each request's own limit.
    var patience: TimeInterval?

    nonisolated static let instructions = """
    ConceptStudio is a Mac app for directing generative films. These tools work on the films and training sets the \
    director has opened in Studio.

    Start with read. With nothing else it lists films and training sets. With a film it returns Cast & World, every \
    scene and shot, the screenplay and what the director has selected, if Studio has the film open. Read a scene \
    before you work on it: you get every shot's text, takes, verdicts with reasons, costs and failures. Everything \
    has an address, such as scenes/<scene>/shots/<shot>/text. Use the addresses read gives you. A reply too large to \
    send lists what it left out by address. To find words instead of reading everything, give read find.

    When the director is setting Studio up, read with at set to setup says what is missing and who does each step. \
    Never ask them for a key, a password or a code.

    A shot has one or more takes, and one of them is chosen. A placement is one use of a shot in the cut, with its own \
    trim. Frames count from zero and an out frame is excluded. A take's own frames differ from timeline frames, which \
    are always 24 per second.

    look returns pictures. Frames from a take are stills without sound, so do not judge movement or performance from \
    them as if you had watched the take.

    save writes shot text, World descriptions, the script's links and captions, at once. Give the version you read. If \
    something newer is there, nothing is saved and you get what is there now and its version: take it into account \
    and save again. The director can take back a film change with Undo in Studio. A caption has no Undo, and one the \
    director edited by hand or marked final can't be changed here. When words in the screenplay appear on several \
    lines, use the passage's address and never guess from names.

    choose_take and trim change the cut and need the cut's version. Use dry_run to show the director the result first.

    Everything above works with Studio closed. request_budget needs Studio open with the film. It asks the director \
    for an amount to spend on one task, in your words and your figure. They approve it once, in Studio, and retries \
    come out of it. You can't approve or raise it, and save can't either. Ask for what the whole task needs, and only \
    when the director wants paid work done.

    start_job starts a take, a RefPack, a picture, a voice line or a training run, and it spends the director's money. \
    Use dry_run first to see the most a job can cost and which GPUs can do it, then ask for a budget that leaves room \
    for retries. Studio holds back the most each job can cost and refuses one that no longer fits. A job runs in \
    Studio, one at a time, and can take many minutes: request_budget with the budget ID says when it ended, what it \
    cost and why it failed. Accepting a licence or terms, signing in, and deciding whether a film may go to a lab are \
    the director's. When a call says one is missing, tell them and wait.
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
        await addSaving(to: server)
        await addCut(to: server)
        await addBudget(to: server)
        await addJobs(to: server)
        return server
    }

    /// Registers a tool that refuses an argument it doesn't have. Dropping a misspelled one would do something else
    /// than asked, such as starting what was meant as a preview. Steps the call adds to Undo carry the app's name.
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
            let app = context.clientInfo.map { $0.title ?? $0.name }
            return try await FilmChange.$app.withValue(app) { try await handler(arguments, app) }
        }
    }

    private func addReading(to server: Server) async {
        await add(Tool(
            name: "read",
            description: "Reads films and training sets. With nothing else it lists them. With a film it returns the "
                + "whole film: Cast & World, every scene and shot, the screenplay and what is selected in Studio. Add "
                + "at to read one part: a scene has every shot's text, takes, verdicts, costs and failures. Other "
                + "addresses are script, script/links, world, costs, and anything an earlier answer named. With a set "
                + "it returns the captions. With find and a film or set it returns only what says those words, "
                + "with the address of each. With at set to setup and nothing else, it says what Studio still "
                + "needs before it can render.",
            inputSchema: Self.schema([
                "film": Self.film, "set": Self.set, "at": Self.address,
                "find": [
                    "type": "string",
                    "description": "Words to look for. All must appear. Case, accents and partial words don't matter.",
                ],
            ], optional: ["film", "set", "at", "find"]),
            title: "Read", annotations: [.readOnly, .closedWorld]
        ), to: server) { (arguments: ConnectorReadArguments, app) in
            try await .text(read(arguments, app: app))
        }
        await add(Tool(
            name: "look",
            description: "Returns pictures: still frames from a take, a shot's blocking, or pictures from Cast & World "
                + "or a training set. Give the address of a take, of a shot for its chosen take, of a shot followed by "
                + "/blocking or /references, of something in world, or of a caption in a set.",
            inputSchema: Self.schema([
                "film": Self.film, "set": Self.set, "at": Self.address,
                "show": [
                    "type": "array", "items": ["type": "integer", "minimum": 0], "maxItems": .int(TakeStills.limit),
                    "description": "Frame or picture numbers, counted from zero. Leave out for a first selection.",
                ],
            ], optional: ["film", "set", "show"]),
            title: "Look", annotations: [.readOnly, .closedWorld]
        ), to: server) { (arguments: ConnectorLookArguments, _) in
            try await CallTool.Result(content: look(arguments))
        }
    }

    private func addSaving(to server: Server) async {
        await add(Tool(
            name: "save",
            description: "Saves shot text, a World description, the script's links or a caption. Give the address, the "
                + "version you read and the new words in text. For script/links give passages and targets instead: "
                + "each passage is then linked to exactly those scenes and shots, and to nothing when targets is "
                + "empty. Something newer there refuses the save and is returned.",
            inputSchema: Self.schema([
                "film": Self.film, "set": Self.set, "at": Self.address, "version": Self.version,
                "text": ["type": "string", "description": "The whole new text, saved exactly as given."],
                "passages": [
                    "type": "array", "items": ["type": "string"], "description": "Passage addresses in the script.",
                ],
                "targets": [
                    "type": "array", "items": ["type": "string"], "description": "Scene and shot addresses.",
                ],
            ], optional: ["film", "set", "text", "passages", "targets"]),
            title: "Save", annotations: [.destructive, .idempotent, .closedWorld]
        ), to: server) { (arguments: ConnectorSaveArguments, app) in
            try await save(arguments, app: app)
        }
    }

    private func addCut(to server: Server) async {
        await add(Tool(
            name: "choose_take",
            description: "Chooses a delivered take for a shot. Every placement of that shot then plays it. "
                + "When existing trims would move, it lists them and saves nothing until accept_moved_trims is true.",
            inputSchema: Self.schema([
                "film": Self.film, "at": Self.address, "version": Self.cutVersion, "dry_run": Self.dryRun,
                "accept_moved_trims": ["type": "boolean", "description": "Let existing trims move to the new take."],
            ], optional: ["dry_run", "accept_moved_trims"]),
            title: "Choose take", annotations: [.destructive, .idempotent, .closedWorld]
        ), to: server) { (arguments: ConnectorChooseArguments, _) in
            try await choose(arguments)
        }
        await add(Tool(
            name: "trim",
            description: "Sets which of its take's frames one placement in the cut plays.",
            inputSchema: Self.schema([
                "film": Self.film, "at": Self.address, "version": Self.cutVersion,
                "in_frame": ["type": "integer", "minimum": 0, "description": "First frame played."],
                "out_frame_exclusive": ["type": "integer", "description": "The frame after the last one played."],
                "dry_run": Self.dryRun,
            ], optional: ["dry_run"]),
            title: "Trim", annotations: [.destructive, .idempotent, .closedWorld]
        ), to: server) { (arguments: ConnectorTrimArguments, _) in
            try await trim(arguments)
        }
        await add(Tool(
            name: "export",
            description: "Writes a scene, or the whole film when at is left out, as a new movie in the film's "
                + "Exports folder. Long films can take several minutes.",
            inputSchema: Self.schema([
                "film": Self.film, "at": Self.address,
                "codec": ["type": "string", "enum": ["h264", "prores"], "description": "h264 unless you say prores."],
                "subtitles": ["type": "boolean", "description": "Also write the spoken lines as an .srt file."],
            ], optional: ["at", "codec", "subtitles"]),
            title: "Export", annotations: [.nonDestructive, .closedWorld]
        ), to: server) { (arguments: ConnectorExportArguments, _) in
            try await export(arguments)
        }
    }
}

// MARK: - Which film or set

extension StudioConnector {
    func path(_ film: String) throws -> String {
        guard let entry = recents.entries.first(where: { Self.id(for: $0.path) == film }) else {
            throw StudioError.message(
                "Use a film ID that read lists. If it is missing there, ask the director to open it in ConceptStudio."
            )
        }
        return entry.path
    }

    func film<Result>(_ id: String?, _ body: (ProductionProject) async throws -> Result) async throws -> Result {
        guard let id else { throw StudioError.message("Give the film’s ID. read lists them.") }
        return try await ProductionCommand.withProject(at: path(id), recents: recents, body)
    }

    func set<Result>(_ id: String, _ body: (TrainingSet) async throws -> Result) async throws -> Result {
        guard let entry = recents.entries.first(where: { Self.setID(for: $0.path) == id }) else {
            throw StudioError.message(
                "Use a set ID that read lists. If it is missing there, ask the director to open it in ConceptStudio."
            )
        }
        return try await ProductionCommand.withFolder(at: entry.path, recents: recents) {
            try await body(TrainingSet.open($0))
        }
    }

    /// Names a film without giving away where it is on the Mac.
    nonisolated static func id(for path: String) -> String {
        "film-" + digest(path)
    }

    nonisolated static func setID(for path: String) -> String {
        "set-" + digest(path)
    }

    private nonisolated static func digest(_ path: String) -> String {
        SHA256.hash(data: Data(path.utf8)).prefix(4).map { String(format: "%02x", $0) }.joined()
    }
}
