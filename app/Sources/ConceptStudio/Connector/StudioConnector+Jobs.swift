import Foundation
import MCP

struct ConnectorJobArguments: Decodable {
    let film: String
    let work: AgentWork
    let budget: String?
    let dryRun: Bool?

    private enum CodingKeys: String, CodingKey {
        case film, budget
        case dryRun = "dry_run"
    }

    init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        film = try fields.decode(String.self, forKey: .film)
        budget = try fields.decodeIfPresent(String.self, forKey: .budget)
        dryRun = try fields.decodeIfPresent(Bool.self, forKey: .dryRun)
        work = try AgentWork(from: decoder)
    }

    func action() throws -> WindowRequest.Action {
        if dryRun == true { return .startJob(work, budget: nil) }
        guard let id = budget.flatMap(UUID.init(uuidString:)) else {
            throw StudioError.message(
                "Give an approved budget’s ID from request_budget, or set dry_run to see the price first."
            )
        }
        return .startJob(work, budget: id)
    }
}

extension StudioConnector {
    func addJobs(to server: Server) async {
        await add(Tool(
            name: "start_job",
            description: "Starts one paid job in the open film, within a budget the director approved. It returns the "
                + "job's ID at once, and the address of what it makes, while the job runs in Studio. With dry_run it "
                + "starts nothing and says the most the job can cost, what it needs and the GPUs to choose from, with "
                + "their memory, price, stock and measured speed. Settings you leave out stay as the film has them.",
            inputSchema: Self.schema([
                "film": Self.film,
                "kind": [
                    "type": "string", "enum": .array(AgentWork.Kind.allCases.map { .string($0.rawValue) }),
                    "description": """
                    take renders a shot. refpack builds a World entry's reference from its pictures. picture makes \
                    stills. voice speaks a character's lines. training trains on the set open in Studio.
                    """,
                ],
                "budget": ["type": "string", "description": "An approved budget's ID from request_budget."],
                "dry_run": ["type": "boolean", "description": "Show the price and the GPUs without starting."],
                "at": [
                    "type": "string",
                    "description": "For a take, scenes/<scene>/shots/<shot>. For a refpack or a voice, world/<id>.",
                ],
                "gpu": ["type": "string", "description": "For a take or training: a GPU as dry_run names it."],
                "speed": ["type": "string", "description": "For a take: a speed from Setup. Otherwise the shot's own."],
                "megapixels": ["type": "number", "description": "For a take: its size, as Setup offers it."],
                "prompt": ["type": "string", "description": "For a picture: what it shows."],
                "cast": [
                    "type": "array", "items": ["type": "string"],
                    "description": "For a picture: World addresses of who and what is in it. Each needs a RefPack.",
                ],
                "shape": ["type": "string", "description": "For a picture, such as 16:9. Otherwise the film's own."],
                "count": ["type": "integer", "enum": [1, 4], "description": "For a picture. 4 unless you say 1."],
                "lines": [
                    "type": "array", "items": ["type": "string"],
                    "description": "For a voice: the words to say. Otherwise those saved for the character.",
                ],
                "direction": [
                    "type": "string", "description": "For a voice: how to say them. Not every voice takes it.",
                ],
                "voice": ["type": "string", "description": "For a voice: another voice than the chosen one."],
            ], optional: [
                "budget", "dry_run", "at", "gpu", "speed", "megapixels", "prompt", "cast", "shape", "count", "lines",
                "direction", "voice",
            ]),
            title: "Start a paid job", annotations: [.nonDestructive, .openWorld]
        ), to: server) { (arguments: ConnectorJobArguments, app) in
            // Studio reads prices, checks accounts and freezes what a job uses before it answers.
            try await .text(askWindow(
                arguments.action(), film: arguments.film, app: app, patience: 90
            ))
        }
    }
}
