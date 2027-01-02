import AppKit
import Foundation

/// What a connector can ask of the open window. A case here is all an AI app can reach, so none approves a budget,
/// raises one or opens an ended one again.
struct WindowRequest: Codable {
    enum Action: Codable {
        case askForBudget(task: String, dollars: Double)
        case reportBudget(UUID)
        /// What the director has in front of them, so “this shot” means something.
        case reportSelection
        /// What setup still needs. About no film.
        case reportSetup
        /// Without a budget it only says what the job would cost.
        case startJob(AgentWork, budget: UUID?)
    }

    /// Raise this when a request or an answer changes shape.
    static let currentVersion = 3

    var version = Self.currentVersion
    /// As the connector names it (`StudioConnector.id(for:)`). Empty for a question about no film.
    let film: String
    /// What the AI app calls itself.
    let app: String?
    let action: Action
}

enum WindowAnswer: Codable {
    case done(String)
    case refused(String)
}

extension StudioSession {
    /// Takes requests from connectors until Studio quits. Called once the window is up.
    func openToAIApps(at path: String = WindowLink.standardPath) {
        guard !agentBudgets.ownsLedger else { return }
        agentBudgets.open(computeReadable: compute.store.failure == nil)
        guard agentBudgets.ownsLedger else { return }
        do {
            try WindowLink.listen(at: path) { [weak self] request in
                let answer = await self?.answer(request) ?? .refused(WindowLink.Failure.closed.localizedDescription)
                return (try? JSONEncoder().encode(answer)) ?? Data()
            }
        } catch { message = "AI apps can’t reach this window. " + Self.describe(error) }
    }

    func answer(_ data: Data) async -> WindowAnswer {
        struct Version: Decodable { let version: Int }
        guard (try? JSONDecoder().decode(Version.self, from: data))?.version == WindowRequest.currentVersion,
              let request = try? JSONDecoder().decode(WindowRequest.self, from: data) else {
            return .refused(WindowLink.Failure.otherVersion.localizedDescription)
        }
        do { return try await .done(carryOut(request)) } catch {
            return .refused(AgentWords.withoutPaths(Self.describe(error), film: production?.directory))
        }
    }

    private func carryOut(_ request: WindowRequest) async throws -> String {
        switch request.action {
        case let .askForBudget(task, dollars):
            let film = try requireOpenFilm(request.film)
            return try AgentBudgetReport(agentBudgets.ask(
                film: request.film, named: film.name, app: request.app, task: task, dollars: dollars
            ), in: film.directory, windowIsBusy: windowIsBusy()).json()
        case let .reportBudget(id):
            if let problem = agentBudgets.problem { throw StudioError.message(problem) }
            guard let budget = agentBudgets.all.first(where: { $0.id == id && $0.film == request.film }) else {
                throw StudioError.message("This film has no such budget. Ask for one with a task and an amount.")
            }
            return try AgentBudgetReport(budget, in: production?.directory, windowIsBusy: windowIsBusy()).json()
        case .reportSelection:
            return try ProductionInspection.json(selectionReport(for: request.film))
        case .reportSetup:
            return try await ProductionInspection.json(setupReport())
        case let .startJob(work, budget):
            return try await FilmChange.$app.withValue(request.app) {
                try await startJob(work, budget: budget, in: request.film)
            }
        }
    }

    /// The film on screen, when it is the one the connector means. Anything that starts or asks for work needs it.
    func requireOpenFilm(_ film: String) throws -> ProductionProject {
        guard let production, !demoMode, StudioConnector.id(for: production.directory.path) == film else {
            throw StudioError.message(
                "This film isn’t the one open in ConceptStudio. Ask the director to open it there and try again."
            )
        }
        return production
    }

    /// The person is in the middle of something: a sheet, an alert or a file panel. Work that needs the window's own
    /// questions must wait, because a second question would cancel the first.
    static func somethingIsInFront() -> Bool {
        guard let app = NSApp else { return false }
        return app.modalWindow != nil || app.windows.contains { $0.attachedSheet != nil }
    }
}

/// A budget as an AI app reads it.
struct AgentBudgetReport: Encodable {
    let budget: UUID
    let task: String
    let state: AgentBudget.State
    let amountUSD, spentUSD, heldBackUSD, leftUSD: Double
    let jobs: [Job]
    let next: String

    /// A job this budget paid for, or holds money back for while it runs.
    struct Job: Encodable {
        let job: UUID
        let title: String
        let hasEnded: Bool
        /// Estimated, once it has ended. Until then, the most it can cost.
        let costUSD: Double
        let problem: String?
    }

    init(_ budget: AgentBudget, in film: URL?, windowIsBusy: Bool) {
        self.budget = budget.id
        task = budget.task
        state = budget.state
        amountUSD = budget.amount
        spentUSD = Self.cents(budget.spent, .up)
        heldBackUSD = Self.cents(budget.held, .up)
        leftUSD = budget.state == .approved ? Self.cents(max(0, budget.left), .down) : 0
        jobs = budget.spending.map {
            Job(
                job: $0.id, title: $0.title, hasEnded: $0.cost != nil, costUSD: Self.cents($0.cost ?? $0.most, .up),
                problem: $0.problem.map { AgentWords.withoutPaths($0, film: film) }
            )
        }
        next = switch budget.state {
        case .waiting:
            (windowIsBusy ? "The director has a dialog open in ConceptStudio and may see this after closing it. " : "")
                + "Ask the director to choose the budget button at the top of the ConceptStudio window. Nothing can "
                + "be spent until they approve. Call this again with the budget ID to see the answer."
        case .approved: "Retries come out of the same budget. Only the director can give you more."
        case .declined: "The director said no. Ask them what they would like instead."
        case .ended: "The director ended this budget. Jobs that had already started carry on."
        }
    }

    private static func cents(_ dollars: Double, _ rule: FloatingPointRoundingRule) -> Double {
        // Rounds to a hundredth of a cent first, so 0.30000000000000004 isn't 31 cents.
        ((dollars * 10000).rounded() / 100).rounded(rule) / 100
    }

    func json() throws -> String {
        try ProductionInspection.json(self)
    }
}
