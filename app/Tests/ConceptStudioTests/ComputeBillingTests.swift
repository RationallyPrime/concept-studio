import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// What a provider status of ERROR means for spend, with the real compute ledger on disk and without one.
@MainActor
struct ComputeBillingTests {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    @Test func rentalSpendMatchesTheWorkerIncludingTheAccruedFloor() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("tests/fixtures/rental-spend.json")
        let policy = try JSONDecoder().decode(RentalFixture.self, from: Data(contentsOf: url))
        #expect(GPUWorkspace.maxWatchdogIdleMinutes == policy.maxIdleMinutes)
        let workspace = makeIsolatedWorkspace(demoMode: false)
        for row in policy.cases {
            var record = podRecord()
            record.hourlyRate = row.hourlyRate
            record.accruedGPUCostUSD = row.floor
            workspace.saved = record
            workspace.pod = record.pod
            #expect(workspace.estimatedPodCost(at: start.addingTimeInterval(row.elapsedSeconds)) == row.spent)
        }
    }

    private func podRecord() -> SavedPod {
        SavedPod(
            pod: RentedPod(
                id: "trainer",
                status: "RUNNING",
                cost: 2,
                gpu: .init(count: 1),
                name: "ConceptStudio-trainer"
            ),
            started: start, hourlyRate: 2, budget: 100, trainer: "aitoolkit", runID: "",
            runpodKey: SavedPod.fingerprint("key")
        )
    }

    /// Refreshes a running pod whose provider now reports `status` and returns the ledger file as written.
    private func ledgerAfterRefresh(reporting status: String) async throws
        -> (ComputeRecords, GPUWorkspace, ComputeService) {
        let url = temporaryTestDirectory("compute-billing").appendingPathComponent("compute.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let preferences = isolatedPreferences()
        let reply = GPUTransport(#"{"id":"trainer","status":"\#(status)","cost":2,"gpu":{"count":1}}"#)
        let gpu = makeWorkspace(reply, preferences, billingDate: { start.addingTimeInterval(1800) })
        gpu.provider = RunPodProvider(key: "key", transport: reply)
        let rental = CockpitPodRental(
            preferences: preferences, credentials: { "key" }, transport: reply,
            queuedWork: { _ in false }, isReady: { _ in false }
        )
        let compute = ComputeService(gpu: gpu, rental: rental, store: ComputeStore(preferences: preferences, url: url))
        #expect(gpu.compute === compute)
        let record = podRecord()
        gpu.saved = record
        gpu.pod = record.pod
        gpu.persist()
        await gpu.refreshState()
        let written = try JSONDecoder().decode(ComputeRecords.self, from: Data(contentsOf: url))
        return (written, gpu, compute)
    }

    @Test func aPodInErrorStaysBillableAndIsNotFrozenInTheLedger() async throws {
        let (ledger, gpu, compute) = try await ledgerAfterRefresh(reporting: "ERROR")
        defer { withExtendedLifetime(compute) {} } // the workspace holds its compute service weakly
        let training = try #require(ledger.training)
        #expect(training.pod.status == "ERROR")
        #expect(gpu.hasRunningPod)
        #expect(training.offlineGPUCharges == nil)
        #expect(training.accruedGPUCostUSD == 0)
        #expect(training.started == start)
    }

    @Test func aPodThatExitedIsFrozenWithItsUnobservedGapReserved() async throws {
        let (ledger, gpu, compute) = try await ledgerAfterRefresh(reporting: "EXITED")
        defer { withExtendedLifetime(compute) {} } // the workspace holds its compute service weakly
        let training = try #require(ledger.training)
        #expect(training.pod.status == "EXITED")
        #expect(!gpu.hasRunningPod)
        #expect(training.offlineGPUCharges != nil)
        #expect(training.accruedGPUCostUSD > 0)
        #expect(training.started == start.addingTimeInterval(1800))
    }

    @Test func demoModeWithoutAStoreRecordsNoChargeAndWritesNoLedger() async throws {
        let preferences = isolatedPreferences()
        let workspace = makeIsolatedWorkspace(preferences: preferences)
        try workspace.configure(runpodKey: "unused", hubToken: "unused", imageName: "demo-image")
        await workspace.refreshOffers()
        await workspace.rent()
        #expect(workspace.hasRunningPod)
        await workspace.stopEverything()
        #expect(workspace.compute == nil)
        #expect(workspace.saved?.offlineGPUCharges == nil)
        #expect(workspace.saved?.unconfirmedSpendReserve ?? 0 == 0)
        #expect(preferences.data(forKey: GPUWorkspace.activePodKey) == nil)
        #expect(preferences.data(forKey: GPUWorkspace.keptPodsKey) == nil)
    }
}

private struct RentalFixture: Decodable {
    let maxIdleMinutes: Int
    let cases: [Example]
    struct Example: Decodable {
        let floor, elapsedSeconds, hourlyRate, spent: Double
    }
}
