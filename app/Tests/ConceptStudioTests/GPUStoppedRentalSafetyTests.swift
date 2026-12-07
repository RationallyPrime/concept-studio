import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

private actor StoppedRentalTransport: HTTPTransport {
    let inner = UnreachableAgentTransport()
    var billing = HTTPResponse(status: 503)
    private(set) var billingQuery: [URLQueryItem] = []
    private(set) var starts = 0
    private(set) var deletions = 0
    private var delayStart = false
    private var omitStartReceipt = false
    private var pendingStart: CheckedContinuation<Void, Never>?

    func holdStartResponse(omitReceipt: Bool) {
        delayStart = true
        omitStartReceipt = omitReceipt
    }

    func releaseStartResponse() {
        delayStart = false
        pendingStart?.resume()
        pendingStart = nil
    }

    func publish(_ records: String) {
        billing = HTTPResponse(status: 200, body: Data("{\"records\":[\(records)]}".utf8))
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        if url.path() == "/v2/billing/pods" {
            billingQuery = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            return billing
        }
        if url.path() == "/v2/pods/test", request.httpMethod == "DELETE" { deletions += 1 }
        if url.path() == "/v2/pods/test", request.value(forHTTPHeaderField: "Authorization") == "Bearer other" {
            return HTTPResponse(status: 404)
        }
        if url.path() == "/v2/pods/test/action", let body = request.httpBody,
           try JSONValue(parsing: body).objectValue?["action"]?.stringValue == "start" {
            starts += 1
            if delayStart { await withCheckedContinuation { pendingStart = $0 } }
            let reply = try await inner.send(request)
            return omitStartReceipt ? HTTPResponse(status: reply.status) : reply
        }
        return try await inner.send(request)
    }
}

@MainActor
@Suite("Recovered pod spend and disk custody")
struct GPUStoppedRentalSafetyTests {
    private func stoppedRental(
        preferences: UserDefaults, transport: StoppedRentalTransport,
        lastObservedAfter: TimeInterval = 900, stoppedAfter: TimeInterval = 8 * 3600
    ) async throws -> GPUWorkspace {
        let workspace = makeWorkspace(transport, preferences)
        let provider = RunPodProvider(key: "fixture", transport: transport)
        let started = try Date("2026-11-29T04:30:00Z", strategy: .iso8601)
        let pod = RentedPod(id: "test", status: "RUNNING", cost: 1, gpu: .init(count: 1))
        workspace.reconciled = true
        workspace.provider = provider
        workspace.budget = 1
        workspace.pod = pod
        workspace.saved = SavedPod(
            pod: pod, started: started, lastObservedGPUCostUSD: lastObservedAfter / 3600,
            lastObservedRunningAt: started.addingTimeInterval(lastObservedAfter), hourlyRate: 1, budget: 1,
            trainer: "aitoolkit", runID: "", runpodKey: SavedPod.fingerprint("fixture"), volumeID: "pod:test",
            adoptedOutputsUnsettled: true
        )
        #expect(workspace.freezePodCost(now: started.addingTimeInterval(stoppedAfter)))
        try await provider.stop(id: pod.id)
        workspace.pod = try await provider.status(id: pod.id)
        workspace.persist()
        return workspace
    }

    @Test func hourlyGPUChargesIncreaseKnownSpendWithoutReleasingTheUnverifiedLimit() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        #expect(workspace.saved?.accruedGPUCostUSD == 8)
        #expect(workspace.unconfirmedSpendReserve == 7.75)
        let row = #"{"startTime":"2026-11-29T05:00:00Z","endTime":"2026-11-29T06:00:00Z","podId":"test","#
            + #""gpuAmount":0.75,"cpuAmount":0,"diskAmount":9,"totalAmount":9.75}"#
        await transport.publish(row)
        await workspace.refreshStoppedGPUCharges()
        #expect(workspace.unconfirmedSpendReserve == 7)
        let query = await transport.billingQuery
        #expect(query.contains(URLQueryItem(name: "startTime", value: "2026-11-29T05:00:00Z")))
        #expect(query.contains(URLQueryItem(name: "endTime", value: "2026-11-29T12:00:00Z")))
        #expect(query.contains(URLQueryItem(name: "bucketSize", value: "hour")))
        #expect(query.contains(URLQueryItem(name: "podId", value: "test")))
        await transport.publish("")
        await workspace.refreshStoppedGPUCharges()
        await transport.publish(row + "," + row)
        await workspace.refreshStoppedGPUCharges()
        #expect(workspace.unconfirmedSpendReserve == 7)
        #expect(workspace.saved?.accruedGPUCostUSD == 8)
        let reopened = makeWorkspace(transport, preferences)
        reopened.reconciled = true
        try reopened.configure(runpodKey: "fixture", hubToken: "")
        #expect(reopened.unconfirmedSpendReserve == 7)
        await reopened.startStoppedComputer()
        #expect(await transport.starts == 0)
        #expect(!reopened.hasRunningPod && reopened.offlineSpendExplanation != nil)
        await reopened.startStoppedComputer(additionalAllowance: 1, forPodID: "not-this-pod")
        #expect(await transport.starts == 0)
        await reopened.startStoppedComputer(additionalAllowance: 1, forPodID: "test")
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        #expect(await transport.starts == 1)
        #expect(reopened.saved?.budget == 9 && reopened.saved?.accruedGPUCostUSD == 8)
        #expect(reopened.unconfirmedSpendReserve == 7)
        #expect(reopened.saved?.adoptedOutputsUnsettled == true)
    }

    @Test func knownSufficientLifetimeCapRestartsWithoutAnAdditionalAllowance() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        workspace.saved?.adoptedRunStopAtUSD = 1
        workspace.saved?.managedWatchdogRunID = "previous-run"
        workspace.budget = 10
        await workspace.startStoppedComputer()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        #expect(await transport.starts == 1 && workspace.saved?.budget == 10)
        #expect(workspace.saved?.adoptedOutputsUnsettled == true)
        #expect(workspace.saved?.adoptedRunStopAtUSD == nil && workspace.saved?.managedWatchdogRunID == nil)
    }

    @Test func higherPostedHourlyChargeWidensTheReserveForUnreportedPartialHours() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(
            preferences: preferences, transport: transport, lastObservedAfter: 3600, stoppedAfter: 3 * 3600
        )
        #expect(workspace.saved?.accruedGPUCostUSD == 3 && workspace.unconfirmedSpendReserve == 2)
        let row = #"{"startTime":"2026-11-29T06:00:00Z","endTime":"2026-11-29T07:00:00Z","podId":"test","#
            + #""gpuAmount":3,"cpuAmount":0,"diskAmount":1,"totalAmount":4}"#
        await transport.publish(row)
        await workspace.refreshStoppedGPUCharges()
        await workspace.refreshStoppedGPUCharges()
        #expect(workspace.saved?.accruedGPUCostUSD == 7 && workspace.unconfirmedSpendReserve == 3)
        await transport.publish("")
        await workspace.refreshStoppedGPUCharges()
        let data = try #require(preferences.data(forKey: GPUWorkspace.activePodKey))
        let restored = try JSONDecoder().decode(SavedPod.self, from: data)
        #expect(restored.accruedGPUCostUSD == 7 && restored.unconfirmedSpendReserve == 3)
        #expect(restored.accruedGPUCostUSD - restored.unconfirmedSpendReserve == 4)
        workspace.budget = 4.5
        await workspace.startStoppedComputer()
        #expect(await transport.starts == 0 && !workspace.hasRunningPod)
    }

    @Test func switchingToKeptPodCannotBorrowAnotherRentalsBudget() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        await workspace.keepStoppedPod()
        workspace.budget = 20
        await workspace.startKeptPod(id: "test")
        #expect(await transport.starts == 0)
        #expect(workspace.pod?.id == "test" && !workspace.hasRunningPod)
        #expect(workspace.saved?.budget == 1 && workspace.budget == 1)
        #expect(workspace.saved?.adoptedOutputsUnsettled == true)
    }

    @Test func unknownRecoveredOutputsGuardActiveAndKeptPodDisksUntilExplicitDisposition() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        workspace.result = TrainingResult(
            runID: "new-run", outputRepo: "", destination: .download, volumeID: "pod:test", state: .pending
        )
        workspace.updateResult(.saved(folder: "/fixture"))
        #expect(workspace.hasUndeliveredPodOutputs)
        workspace.acknowledgeAdoptedOutputs(forPodID: "unrelated")
        #expect(workspace.hasUndeliveredPodOutputs)
        await workspace.terminate()
        #expect(await transport.deletions == 0)
        await workspace.keepStoppedPod()
        #expect(!workspace.undeliveredKeptPodOutputs(id: "test").isEmpty)
        await workspace.removeKeptPod(id: "test")
        #expect(await transport.deletions == 0)
        await workspace.removeKeptPod(id: "test", discardingUndeliveredOutputs: true)
        #expect(await transport.deletions == 1 && workspace.keptPods.isEmpty)
    }

    @Test(arguments: [ComputeJob.Kind.referenceBuild, .upscale])
    func networkVolumeJobRequiresConfirmationToRemoveItsOriginalPod(kind: ComputeJob.Kind) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        workspace.saved?.volumeID = "network-volume"
        workspace.saved?.adoptedOutputsUnsettled = false
        var job = ComputeJob(kind: kind, origin: temporaryTestDirectory(), state: .retained)
        job.podID = "test"
        job.remoteID = "retained-run"
        workspace.computeJobs = ComputeJobList(records: [job])
        let outputs = [job.title + " · retained-run"]

        #expect(workspace.undeliveredPodOutputs == outputs)
        await workspace.terminate()
        try #require(await transport.deletions == 0)
        await workspace.keepStoppedPod()
        #expect(workspace.undeliveredKeptPodOutputs(id: "test") == outputs)
        await workspace.removeKeptPod(id: "test")
        #expect(await transport.deletions == 0)
        await workspace.removeKeptPod(id: "test", discardingUndeliveredOutputs: true)
        #expect(await transport.deletions == 1)
    }

    @Test func acknowledgingRecoveredMediaLeavesNamedPendingOutputsUnderCustody() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = try await stoppedRental(preferences: preferences, transport: StoppedRentalTransport())
        workspace.result = TrainingResult(
            runID: "known-run", outputRepo: "", destination: .download, volumeID: "pod:test", state: .pending
        )
        workspace.acknowledgeAdoptedOutputs(forPodID: "test")
        #expect(workspace.saved?.adoptedOutputsUnsettled == false)
        #expect(workspace.undeliveredPodOutputs == ["training run known-run"])
    }

    @Test(arguments: [false, true])
    func changingAccountsWhileRestartingTracksTheAcceptedStartUnderItsRequestingKey(omitReceipt: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        workspace.budget = 10
        await transport.holdStartResponse(omitReceipt: omitReceipt)
        let work = Task { await workspace.startStoppedComputer() }
        for _ in 0 ..< 300 where await transport.starts == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await transport.starts == 1)
        try workspace.configure(runpodKey: "other", hubToken: "")
        await transport.releaseStartResponse()
        await work.value
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        #expect(workspace.hasRunningPod && workspace.saved?.runpodKey == SavedPod.fingerprint("fixture"))
        #expect(!workspace.podTrustsRunPodKey)
        #expect(await transport.starts == 1)
    }

    @Test func anotherAccountsMissingResponseKeepsRecoveredDiskCustody() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = StoppedRentalTransport()
        let workspace = try await stoppedRental(preferences: preferences, transport: transport)
        await workspace.keepStoppedPod()
        try workspace.configure(runpodKey: "other", hubToken: "")
        let otherProvider = try #require(workspace.provider)
        #expect(try await workspace.forgetMissingKeptPods(otherProvider).isEmpty)
        await workspace.removeKeptPod(id: "test")
        #expect(await transport.deletions == 0)
        #expect(workspace.keptPods.first?.adoptedOutputsUnsettled == true)
    }
}
