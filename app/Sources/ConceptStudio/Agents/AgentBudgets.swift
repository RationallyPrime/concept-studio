import ConceptCore
import Foundation
import Observation

/// The ledger of what AI apps may spend. Only the open window has it, and every check and its write happen in one
/// step on the main actor, so two jobs can't both take the last dollar. Each change is on disk before it counts.
@MainActor @Observable
final class AgentBudgets {
    private(set) var all: [AgentBudget] = []
    /// Whether the window shows them.
    var isPresented = false
    /// Why no budget can be used. A ledger that can't be read is never treated as an empty one.
    private(set) var problem: String? = "Budgets for AI apps are not available yet."
    @ObservationIgnored private let url: URL
    @ObservationIgnored private var lock: FileLock?
    @ObservationIgnored private let computeRow: @MainActor (UUID) -> ComputeJob?
    @ObservationIgnored private let rental: @MainActor (UUID) -> AgentRental
    /// Jobs whose `work` has not returned yet.
    @ObservationIgnored private var starting: Set<UUID> = []

    init(
        url: URL, rental: @escaping @MainActor (UUID) -> AgentRental = { _ in .mayBill },
        computeRow: @escaping @MainActor (UUID) -> ComputeJob?
    ) {
        self.url = url
        self.rental = rental
        self.computeRow = computeRow
    }

    /// False in a second copy of Studio, which must leave the ledger and the link alone.
    var ownsLedger: Bool {
        lock != nil
    }

    /// Keeps the ledger beside Compute's record, and settles each job when its row there ends.
    convenience init(for compute: ComputeService) {
        self.init(
            url: compute.store.url.deletingLastPathComponent().appendingPathComponent("agent-budgets.json"),
            rental: { [weak compute] id in compute?.agentRental(id) ?? .mayBill },
            computeRow: { [weak compute] id in compute?.jobs.records.first { $0.id == id } }
        )
        compute.jobsChanged = { [weak self] in self?.settleFinished() }
        compute.store.forgotAgentRental = { [weak self] id, cost in
            guard let self, let job = running.first(where: { $0.id == id }) else { return }
            try? settle(id, cost: cost ?? job.most)
        }
    }

    var waiting: [AgentBudget] {
        all.filter { $0.state == .waiting }
    }

    /// What a list that already shows `shown` shows next. Rows keep their place, also once they are answered, and a
    /// request that arrives goes last. Otherwise an app could put its Approve button under a click meant for another.
    func listed(after shown: [UUID]) -> [AgentBudget] {
        let new = all.filter { $0.isOpen && !shown.contains($0.id) }
        return shown.compactMap { id in all.first { $0.id == id } }
            + new.filter { $0.state == .waiting } + new.filter { $0.state != .waiting }
    }

    /// What the approved budgets still have, or nil when there are none.
    var left: Double? {
        let approved = all.filter { $0.state == .approved }
        return approved.isEmpty ? nil : approved.reduce(0) { $0 + max(0, $1.left) }
    }

    /// Takes the ledger for this copy of Studio. `computeReadable` is false when Compute's own record is damaged.
    func open(computeReadable: Bool) {
        guard lock == nil else { return }
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            guard let lock = FileLock(url.appendingPathExtension("lock")) else {
                throw StudioError.message("Another copy of ConceptStudio is open. Quit one of them.")
            }
            self.lock = lock
            if FileManager.default.fileExists(atPath: url.path) {
                all = try JSONDecoder().decode([AgentBudget].self, from: Data(contentsOf: url))
            }
            problem = nil
        } catch {
            problem = "Studio can’t use the record of budgets for AI apps. " + error.localizedDescription
            return
        }
        guard computeReadable else { return }
        settleFinished()
        let quit = "ConceptStudio quit before this job was sent."
        for job in running {
            if job.kind.hasComputeRow {
                // The row comes before anything is sent.
                if computeRow(job.id) == nil { try? settle(job.id, cost: 0, problem: quit) }
            } else if job.kind.isRental {
                if case .never = rental(job.id) { try? settle(job.id, cost: 0, problem: quit) }
            } else {
                try? settle(
                    job.id,
                    cost: job.most,
                    problem: "ConceptStudio quit before this job ended. It may have "
                        + "been charged, so it counts as the most it could cost."
                )
            }
        }
    }

    // MARK: Asking

    /// A repeated call while the first still waits returns the same request.
    func ask(film: String, named name: String, app: String?, task: String, dollars: Double) throws -> AgentBudget {
        let task = task.trimmingCharacters(in: .whitespacesAndNewlines)
        // Whole cents, so the amount approved is the amount shown.
        let amount = (dollars * 100).rounded() / 100
        guard !task.isEmpty else { throw StudioError.message("Say what the budget is for.") }
        guard amount.isFinite, amount >= 0.01 else {
            throw StudioError.message("Ask for an amount in US dollars, at least 0.01.")
        }
        if let same = waiting.first(where: { $0.film == film && $0.task == task && $0.amount == amount }) {
            return same
        }
        let budget = AgentBudget(
            id: UUID(), film: film, filmName: name, app: app, task: task, amount: amount, asked: Date()
        )
        try save(all + [budget])
        return budget
    }

    // MARK: The person's answers

    // Only the window's buttons call these. `WindowRequest` has no case that leads here.

    func approve(_ id: UUID) throws {
        try change(id, from: .waiting, to: .approved)
    }

    func decline(_ id: UUID) throws {
        try change(id, from: .waiting, to: .declined)
    }

    func end(_ id: UUID) throws {
        try change(id, from: .approved, to: .ended)
    }

    private func change(_ id: UUID, from old: AgentBudget.State, to new: AgentBudget.State) throws {
        var next = all
        guard let index = next.firstIndex(where: { $0.id == id && $0.state == old }) else { return }
        next[index].state = new
        try save(next)
    }

    // MARK: Spending

    /// The one way an AI app's job starts. Holds back the most `job` can cost, or throws the reason it can't and
    /// starts nothing. Then runs `work` and puts the estimated cost in place of the hold when the job ends.
    ///
    /// `work` submits the job under `job.id` and returns what it cost, or nil to take the cost from its Compute row.
    /// A job that may still run stays held, and is settled when Compute learns its end, also after a restart. One that
    /// ended without a known cost counts as the most it could cost.
    @discardableResult
    func start(
        _ job: AgentJob, from id: UUID, film: String, work: @escaping @MainActor () async throws -> Double?
    ) throws -> Task<Void, any Error> {
        try hold(job, from: id, film: film)
        starting.insert(job.id)
        return Task {
            do {
                let cost = try await work()
                starting.remove(job.id)
                if let cost { return try settle(job.id, cost: cost) }
                // It had nothing to send.
                if job.kind.hasComputeRow, computeRow(job.id) == nil { return try settle(job.id, cost: 0) }
                settleFinished()
            } catch {
                starting.remove(job.id)
                let problem = StudioSession.describe(error)
                // First, because a row that ended is settled as the most it could cost.
                if let cost = knownCost(job, error) { try? settle(job.id, cost: cost, problem: problem) }
                try? record(problem, of: job.id)
                settleFinished()
                throw error
            }
        }
    }

    /// Replaces a hold with the estimated cost. The first cost stands.
    private func settle(_ job: UUID, cost: Double, problem: String? = nil) throws {
        guard cost.isFinite, cost >= 0 else { return }
        var next = all
        for index in next.indices {
            guard let row = next[index].spending.firstIndex(where: { $0.id == job && $0.cost == nil }) else { continue }
            next[index].spending[row].cost = cost
            if let problem { next[index].spending[row].problem = problem }
            return try save(next)
        }
    }

    private func record(_ problem: String, of job: UUID) throws {
        var next = all
        for index in next.indices {
            guard let row = next[index].spending.firstIndex(where: { $0.id == job }) else { continue }
            next[index].spending[row].problem = problem
        }
        if next != all { try save(next) }
    }

    /// Settles the jobs Compute knows the end of.
    func settleFinished() {
        for job in running {
            if job.kind.hasComputeRow, let row = computeRow(job.id), row.state == .done || row.state == .failed {
                let problem = row.state == .failed && !row.detail.isEmpty ? row.detail : nil
                // A refused job's row ends before `start` hears the refusal, which says that it cost nothing.
                guard row.settledCost != nil || !starting.contains(job.id) else { continue }
                try? settle(job.id, cost: row.settledCost ?? job.most, problem: problem)
            } else if job.kind.isRental, case let .stopped(cost) = rental(job.id) {
                try? settle(job.id, cost: cost ?? job.most)
            }
        }
    }

    private var running: [AgentBudget.Spending] {
        all.flatMap(\.spending).filter { $0.cost == nil }
    }

    /// Checked before a job's questions are put to the person: an app without money has no business asking them.
    @discardableResult
    func requireApproved(_ id: UUID, film: String) throws -> Int {
        if let problem { throw StudioError.message(problem) }
        guard let index = all.firstIndex(where: { $0.id == id && $0.film == film }) else {
            throw StudioError.message("This film has no such budget. Ask for one first.")
        }
        guard all[index].state == .approved else { throw StudioError.message(all[index].state.refusal) }
        return index
    }

    private func hold(_ job: AgentJob, from id: UUID, film: String) throws {
        let index = try requireApproved(id, film: film)
        var next = all
        let budget = next[index], most = job.most.dollars
        guard most.isFinite, most > 0 else {
            throw StudioError.message("Studio can’t tell what this job could cost, so it did not start.")
        }
        guard !all.contains(where: { $0.spending.contains { $0.id == job.id } }) else {
            throw StudioError.message("This job has already started.")
        }
        // The sums are binary fractions of dollars. A millionth is rounding, not money.
        guard most <= budget.left + 0.000001 else {
            throw StudioError.message(
                "This job could cost up to \(StudioMoney.format(most)), and the budget has "
                    + "\(StudioMoney.format(max(0, budget.left))) left. "
                    + (budget.held > 0 ? "\(StudioMoney.format(budget.held)) is held back for jobs that have not "
                        + "ended, and part of it may come back. " : "")
                    + "Nothing was started. Choose a cheaper job, or ask the director for another budget."
            )
        }
        next[index].spending.append(.init(id: job.id, kind: job.kind, title: job.title, most: most))
        try save(next)
    }

    /// What a job that failed cost, or nil when only Compute can find out.
    private func knownCost(_ job: AgentJob, _ error: any Error) -> Double? {
        if let failure = error as? AgentJobFailure { return failure.cost }
        if job.kind.isRental {
            if case .never = rental(job.id) { return 0 }
            return nil
        }
        // Nothing else will ever say what a voice line cost.
        guard job.kind.hasComputeRow else { return job.most.dollars }
        if computeRow(job.id) == nil { return 0 }
        // RunPod refused it. In a job of two stages, the first has already run.
        return error is RunPodServerless.SubmissionRejected && job.most.stages == 1 ? 0 : nil
    }

    private func save(_ next: [AgentBudget]) throws {
        if let problem { throw StudioError.message(problem) }
        try AtomicFile.write(JSONEncoder().encode(next), to: url, mode: 0o600)
        all = next
    }
}

private extension AgentBudget.State {
    var refusal: String {
        switch self {
        case .waiting: "The director has not approved this budget yet."
        case .approved: ""
        case .declined: "The director declined this budget."
        case .ended: "The director ended this budget."
        }
    }
}

extension ComputeJob {
    /// The estimated cost of a job that has ended, or nil while it runs or when nobody measured it.
    var settledCost: Double? {
        guard state == .done || state == .failed else { return nil }
        // Removed from the queue before Studio gave it a GPU.
        return cost ?? (state == .failed && startedAt == nil && remoteID == nil ? 0 : nil)
    }
}

/// Held until this copy of Studio quits or crashes: the system releases it either way.
private final class FileLock: Sendable {
    private let file: Int32

    init?(_ url: URL) {
        file = Darwin.open(url.path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard file >= 0, flock(file, LOCK_EX | LOCK_NB) == 0 else { return nil }
    }

    deinit { if file >= 0 { close(file) } }
}
