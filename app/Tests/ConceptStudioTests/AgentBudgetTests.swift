@testable import ConceptStudio
import Foundation
import Testing

/// The ledger with stand-in jobs: nothing here is sent anywhere.
@MainActor struct AgentBudgetTests {
    /// Compute's rows, which the ledger reads the end of a job from.
    @MainActor private final class Rows {
        var all: [UUID: ComputeJob] = [:]
        /// Compute tells the ledger of every change at once.
        var changed: @MainActor () -> Void = {}

        func set(_ id: UUID, _ state: ComputeJob.State, cost: Double? = nil, sent: Bool = true) {
            var row = ComputeJob(id: id, kind: .render, origin: URL(fileURLWithPath: "/film"), state: state)
            row.cost = cost
            if sent { (row.startedAt, row.remoteID) = (Date(), "job") }
            all[id] = row
            changed()
        }
    }

    private let url = temporaryTestDirectory().appendingPathComponent("agent-budgets.json")
    private let rows = Rows()
    private let film = "film-1"

    private func open() -> AgentBudgets {
        let budgets = AgentBudgets(url: url) { [rows] in rows.all[$0] }
        budgets.open(computeReadable: true)
        rows.changed = { [weak budgets] in budgets?.settleFinished() }
        return budgets
    }

    private func approved(_ dollars: Double, in budgets: AgentBudgets) throws -> UUID {
        let budget = try budgets.ask(film: film, named: "Film", app: nil, task: "Fix the coat", dollars: dollars)
        try budgets.approve(budget.id)
        return budget.id
    }

    private func job(_ dollars: Double, _ kind: AgentJob.Kind = .render) -> AgentJob {
        let price = ServerlessPost.Price(hourlyRate: dollars, seconds: 3600, account: "account")
        return AgentJob(id: UUID(), kind: kind, title: "Take", most: MostItCanCost(serverless: [price]))
    }

    @Test func aJobOverTheBudgetIsRefusedAlsoAtTheSameMomentAndAfterReopening() async throws {
        let (id, running) = try await twoAtTheSameMoment()
        // The first copy of Studio is gone, and its job still runs.
        let budgets = open()
        #expect(budgets.all.first?.held == 3)
        var ran = false
        #expect(throws: StudioError.self) { try budgets.start(job(3), from: id, film: film) { ran = true; return nil } }
        #expect(!ran)
        rows.set(running, .done, cost: 1)
        budgets.settleFinished()
        #expect(budgets.all.first?.left == 4)
        try await budgets.start(job(4), from: id, film: film) { 3.5 }.value
        #expect(budgets.all.first?.spent == 4.5)
    }

    private func twoAtTheSameMoment() async throws -> (budget: UUID, running: UUID) {
        let budgets = open(), id = try approved(5, in: budgets)
        var started: [UUID] = []
        #expect(throws: StudioError.self) {
            try budgets.start(job(5.01), from: id, film: film) { started.append(UUID()); return nil }
        }
        let attempts = [job(3), job(3)].map { one in
            Task {
                try await budgets.start(one, from: id, film: film) {
                    started.append(one.id)
                    rows.set(one.id, .running)
                    return nil
                }.value
            }
        }
        var refusals = 0
        for attempt in attempts {
            do { try await attempt.value } catch { refusals += 1 }
        }
        #expect(refusals == 1)
        #expect(started.count == 1)
        return try (id, #require(started.first))
    }

    @Test func moneyComesBackOnlyForAJobThatCertainlyWasNotSent() async throws {
        struct Lost: Error {}
        let budgets = open(), id = try approved(10, in: budgets)
        func left(after one: AgentJob, _ work: @escaping @MainActor () throws -> Double?) async throws -> Double {
            let before = try #require(budgets.all.first).left
            _ = try? await budgets.start(one, from: id, film: film, work: work).value
            return try #require(budgets.all.first).left - before
        }
        // It failed before Compute had a row, and a row comes before anything is sent.
        #expect(try await left(after: job(1)) { throw Lost() } == 0)
        // RunPod refused it.
        let refused = job(1)
        #expect(try await left(after: refused) {
            rows.set(refused.id, .failed)
            throw RunPodServerless.SubmissionRejected(detail: "No")
        } == 0)
        // No answer came back, so it may be running.
        let unknown = job(1)
        #expect(try await left(after: unknown) {
            rows.set(unknown.id, .unknown)
            throw Lost()
        } == -1)
        // It ended, but nobody measured it, so it counts as the most it could cost.
        let unmeasured = job(1)
        #expect(try await left(after: unmeasured) {
            rows.set(unmeasured.id, .failed)
            return nil
        } == -1)
        // A voice has no row to say what became of it.
        #expect(try await left(after: job(1, .voice)) { throw Lost() } == -1)
        // Its first stage ran before RunPod refused the second.
        let price = ServerlessPost.Price(hourlyRate: 1, seconds: 1800, account: "account")
        let staged = AgentJob(
            id: UUID(), kind: .render, title: "Take", most: MostItCanCost(serverless: [price, price])
        )
        #expect(try await left(after: staged) {
            rows.set(staged.id, .failed)
            throw RunPodServerless.SubmissionRejected(detail: "No")
        } == -1)
        rows.set(unknown.id, .done, cost: 0.25)
        budgets.settleFinished()
        #expect(budgets.all.first?.spent == 3.25)
        #expect(budgets.all.first?.held == 0)
    }

    /// Studio quit while each of these ran.
    @Test func afterAQuitAJobCountsAsWhatItMayHaveCost() throws {
        let first = open(), id = try approved(10, in: first)
        let rented = job(1, .training), unrented = job(2, .training), spoken = job(3, .voice)
        for one in [rented, unrented, spoken] {
            try first.start(one, from: id, film: film) { try await Task.sleep(for: .seconds(60)); return nil }
        }
        var gpu = AgentRental.mayBill
        let copy = url.deletingLastPathComponent().appendingPathComponent("reopened.json")
        try FileManager.default.copyItem(at: url, to: copy)
        let budgets = AgentBudgets(url: copy, rental: { $0 == rented.id ? gpu : .never }, computeRow: { _ in nil })
        budgets.open(computeReadable: true)
        func cost(_ one: AgentJob) -> Double? {
            budgets.all.first?.spending.first { $0.id == one.id }?.cost
        }
        #expect(cost(rented) == nil)
        #expect(cost(unrented) == 0)
        #expect(cost(spoken) == 3)
        gpu = .stopped(cost: 0.5)
        budgets.settleFinished()
        #expect(cost(rented) == 0.5)
    }

    @Test func onlyAnApprovedBudgetOfThisFilmPaysAndEachJobOnce() throws {
        let budgets = open()
        let asked = try budgets.ask(film: film, named: "Film", app: nil, task: "Fix the coat", dollars: 5)
        func starts(_ one: AgentJob, film: String) -> Bool {
            (try? budgets.start(one, from: asked.id, film: film) { 0 }) != nil
        }
        #expect(!starts(job(1), film: film))
        try budgets.approve(asked.id)
        #expect(!starts(job(1), film: "film-2"))
        let once = job(1)
        #expect(starts(once, film: film))
        #expect(!starts(once, film: film))
        try budgets.end(asked.id)
        #expect(!starts(job(1), film: film))
        try budgets.approve(asked.id)
        #expect(budgets.all.first?.state == .ended)
    }

    @Test func aRequestThatArrivesNeverMovesOneOnScreen() throws {
        let budgets = open()
        func ask(_ dollars: Double) throws -> UUID {
            try budgets.ask(film: film, named: "Film", app: nil, task: "Fix the coat", dollars: dollars).id
        }
        var shown: [UUID] = []
        func look() -> [UUID] {
            shown = budgets.listed(after: shown).map(\.id)
            return shown
        }
        let paying = try approved(1, in: budgets), small = try ask(5), other = try ask(6)
        #expect(look() == [small, other, paying])
        let large = try ask(500)
        #expect(look() == [small, other, paying, large])
        // An answered row stays, so a double click can't reach the next request.
        try budgets.approve(small)
        try budgets.decline(other)
        try budgets.end(paying)
        #expect(look() == [small, other, paying, large])
        // Opened again, it starts with what waits.
        #expect(budgets.listed(after: []).map(\.id) == [large, small])
    }

    @Test func aDamagedLedgerOrASecondCopyOfStudioPaysForNothing() throws {
        let first = open()
        _ = try approved(5, in: first)
        let second = open()
        #expect(!second.ownsLedger)
        #expect(throws: StudioError.self) { try approved(5, in: second) }

        let damaged = temporaryTestDirectory().appendingPathComponent("agent-budgets.json")
        try FileManager.default.createDirectory(
            at: damaged.deletingLastPathComponent(), withIntermediateDirectories: true
        )
        try Data("half a fi".utf8).write(to: damaged)
        let budgets = AgentBudgets(url: damaged) { _ in nil }
        budgets.open(computeReadable: true)
        #expect(throws: StudioError.self) { try approved(5, in: budgets) }
        #expect(try Data(contentsOf: damaged) == Data("half a fi".utf8))
    }
}
