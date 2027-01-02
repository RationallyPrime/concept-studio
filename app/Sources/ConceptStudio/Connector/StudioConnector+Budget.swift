import Foundation
import MCP

struct ConnectorBudgetArguments: Decodable {
    let film: String
    let task: String?
    let amountUSD: Double?
    let budget: String?

    enum CodingKeys: String, CodingKey {
        case film, task, budget
        case amountUSD = "amount_usd"
    }

    func action() throws -> WindowRequest.Action {
        switch (task, amountUSD, budget) {
        case let (task?, amount?, nil): return .askForBudget(task: task, dollars: amount)
        case let (nil, nil, budget?):
            guard let id = UUID(uuidString: budget) else {
                throw StudioError.message("Use the budget ID this tool returned.")
            }
            return .reportBudget(id)
        default:
            throw StudioError.message("Give task and amount_usd to ask for a budget, or budget to see its state.")
        }
    }
}

extension StudioConnector {
    func addBudget(to server: Server) async {
        await add(Tool(
            name: "request_budget",
            description: "Asks the director to approve an amount to spend on one task in the open film, or reports a "
                + "budget's state and jobs. Give task and amount_usd to ask. It returns a budget ID at once, and the "
                + "director answers in ConceptStudio. Give budget instead to see whether it was approved, what is "
                + "left, and what each job cost or why it failed.",
            inputSchema: Self.schema([
                "film": Self.film,
                "task": [
                    "type": "string",
                    "description": "What you want to do with the money, in plain words. The director reads this.",
                ],
                "amount_usd": [
                    "type": "number", "minimum": 0.01,
                    "description": "The most you may spend on the whole task, retries included, in US dollars.",
                ],
                "budget": ["type": "string", "description": "A budget ID from an earlier call. Keep it."],
            ], optional: ["task", "amount_usd", "budget"]),
            title: "Request budget", annotations: [.nonDestructive, .closedWorld]
        ), to: server) { (arguments: ConnectorBudgetArguments, app) in
            try await .text(askWindow(arguments.action(), film: arguments.film, app: app))
        }
    }

    /// What is still missing before Studio can render. It works before any film exists.
    func setupReport(app: String?) async throws -> String {
        do {
            // Studio checks the accounts before it answers.
            return try await askWindow(.reportSetup, film: nil, app: app, patience: 90)
        } catch WindowLink.Failure.closed {
            return try ProductionInspection.json(SetupReport.closed)
        }
    }

    /// Everything that needs the open window goes through here.
    func askWindow(
        _ action: WindowRequest.Action, film: String?, app: String?, patience: TimeInterval = 20
    ) async throws -> String {
        if let film { _ = try path(film) }
        let request = try JSONEncoder().encode(WindowRequest(film: film ?? "", app: app, action: action))
        let reply = try await WindowLink.ask(request, at: window, patience: self.patience ?? patience)
        guard let answer = try? JSONDecoder().decode(WindowAnswer.self, from: reply) else {
            throw WindowLink.Failure.otherVersion
        }
        switch answer {
        case let .done(text): return text
        case let .refused(reason): throw StudioError.message(reason)
        }
    }
}
