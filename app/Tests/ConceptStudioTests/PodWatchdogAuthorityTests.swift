import ConceptCore
@testable import ConceptStudio
import Foundation
import Observation
import Testing

actor WatchdogResponseGate {
    private let arrivalOrCompletion = AsyncGate()
    private var held = false
    private let released = AsyncGate()

    func hold() async {
        held = true
        await arrivalOrCompletion.open()
        await released.wait()
    }

    func awaitArrival(during operation: Task<Void, Never>?) async throws {
        Task { await operation?.value; await arrivalOrCompletion.open() }
        await arrivalOrCompletion.wait()
        guard held else {
            await released.open()
            throw StudioError.message("The operation finished without the expected watchdog request.")
        }
    }

    func release() async {
        await released.open()
    }
}

@MainActor
@Suite("Pod watchdog authority and custody acknowledgements")
struct PodWatchdogAuthorityTests {
    private static let accountA = "rpa_secret_test_key"
    private static let accountB = "fixture-another-account"

    @Test func aMissingRequestFailsWhenItsOperationFinishes() async {
        let gate = WatchdogResponseGate()
        await #expect(throws: StudioError.self) { try await gate.awaitArrival(during: Task {}) }
        await gate.hold() // a late request must be able to finish too
    }

    private func quitWarning(for workspace: GPUWorkspace, preferences: UserDefaults) async throws -> StudioPrompt {
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        session.gpu = workspace
        let presented = AsyncGate()
        _ = withObservationTracking { session.pendingPrompt } onChange: { Task { await presented.open() } }
        let decision = Task {
            let result = await session.decideClose(.quit)
            await presented.open()
            return result
        }
        defer { decision.cancel() }
        await presented.wait()
        let prompt = try #require(session.pendingPrompt)
        session.answer(prompt, .cancel)
        #expect(await decision.value == nil)
        return prompt
    }

    @Test(arguments: ["hourly_rate_usd", "pod_id", "keep_running_when_idle", "outputs_unsettled"])
    func quitWaitsForTheCorrectPolicyToBeAcknowledged(field: String) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        let changed: JSONValue = switch field {
        case "hourly_rate_usd": .double(0)
        case "pod_id": .string("different-pod")
        default: .bool(true)
        }
        await transport.changeRemotePolicy([field: changed])
        let gate = await transport.delayNextReply("PUT", "/watchdog")
        let correction = Task { await workspace.refresh() }
        defer { Task { await gate.release() } }
        try await gate.awaitArrival(during: correction)
        let pending = try await quitWarning(for: workspace, preferences: preferences)
        #expect(!workspace.podWatchdogPolicyMatches)
        #expect(pending.message.contains("are not enforced"))
        await gate.release()
        await correction.value
        let confirmed = try await quitWarning(for: workspace, preferences: preferences)
        #expect(workspace.podWatchdogPolicyMatches)
        guard case let .stopWork(work) = confirmed.kind else {
            Issue.record("Expected a quit warning for a running GPU")
            return
        }
        #expect(work.podWatchdogProtects)
    }

    @Test(arguments: [true, false])
    func liveOutputCustodyRenewsOnlyWithAgentSupport(renewable: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(
            .secure, renewableHoldSupported: renewable, preferences: preferences
        )
        workspace.saved?.adoptedOutputsUnsettled = true
        let before = await transport.watchdogPutBodies.count
        await workspace.refresh()
        let afterFirst = await transport.watchdogPutBodies.count
        #expect(afterFirst > before)
        let first = try #require(await transport.watchdogPutBodies.last)
        #expect(first["outputs_unsettled"] == .bool(true))
        #expect(first["renew_output_hold"] == (renewable ? .bool(true) : nil))
        #expect(workspace.watchdogStatus?.renewOutputHold == renewable)
        await workspace.refresh()
        let afterSecond = await transport.watchdogPutBodies.count
        let prompt = try await quitWarning(for: workspace, preferences: preferences)
        guard case let .stopWork(work) = prompt.kind else {
            Issue.record("Expected a quit warning for a running GPU")
            return
        }
        #expect(work.podWatchdogProtects == renewable)
        if renewable {
            #expect(afterSecond > afterFirst)
            let renewed = try #require(await transport.watchdogPutBodies.last)
            #expect(renewed["renew_output_hold"] == .bool(true))
            #expect(renewed["runpod_api_key"] == nil)
            await transport.changeRemotePolicy(["renew_output_hold": .bool(false)])
            await transport.setPutFails(true)
            await workspace.refresh()
            let persistent = try await quitWarning(for: workspace, preferences: preferences)
            #expect(workspace.watchdogStatus?.outputsUnsettled == true)
            #expect(workspace.watchdogStatus?.renewOutputHold == false)
            #expect(persistent.message.contains("are not enforced"))
        } else {
            #expect(afterSecond == afterFirst)
            #expect(prompt.message.contains("are not enforced"))
        }
    }

    @Test(arguments: ["provider status", "agent key acknowledgement"])
    func lateRepliesFromThePreviousAccountCannotAuthorizeTheCurrentKey(reply: String) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        let isProviderStatus = reply == "provider status"
        await transport.refuseProviderReads(for: Self.accountB)
        let gate = await transport.delayNextReply(
            isProviderStatus ? "GET" : "PUT", isProviderStatus ? "/v2/pods/test" : "/watchdog"
        )
        if !isProviderStatus {
            await transport.seedRemoteWatchdog(budget: 10, canSelfStop: false, credentialSource: "none")
        }
        let request = Task {
            if isProviderStatus { await workspace.refresh() } else { await workspace.syncWatchdogNow() }
        }
        defer { Task { await gate.release() } }
        try await gate.awaitArrival(during: request)
        if !isProviderStatus {
            #expect(await transport.watchdogPutBodies.last?["runpod_api_key"] == .string(Self.accountA))
        }
        try workspace.configure(runpodKey: Self.accountB, hubToken: "")
        #expect(!workspace.podWatchdogProtectsOffline)
        await gate.release()
        await request.value
        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        #expect(workspace.verifiedPodKeyFingerprint == nil)
        #expect(workspace.acknowledgedWatchdogKeyFingerprint == nil)
        #expect(await transport.watchdogPutBodies.allSatisfy { $0["runpod_api_key"] != .string(Self.accountB) })
        let warning = try await quitWarning(for: workspace, preferences: preferences)
        #expect(warning.message.contains("are not enforced"))
    }

    @Test func latePodListCannotAdoptAnotherAccountsRental() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        await inner.list([
            #"{"id":"test","name":"ConceptStudio-accountA","status":"RUNNING","cost":1,"gpu":{"count":1},"#
                + #""cloud":"SECURE","image":"ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.6.0"}"#,
        ])
        let transport = WatchdogAgentTransport(inner)
        await transport.refuseProviderReads(for: Self.accountB)
        let workspace = makeWorkspace(transport, preferences, billingDate: { watchdogBillingDate })
        workspace.provider = RunPodProvider(key: Self.accountA, transport: transport)
        let gate = await transport.delayNextReply("GET", "/v2/pods")
        let list = Task { await workspace.reconcile() }
        defer { Task { await gate.release() } }
        try await gate.awaitArrival(during: list)
        try workspace.configure(runpodKey: Self.accountB, hubToken: "")
        await gate.release()
        await list.value
        await workspace.reconcile()
        #expect(workspace.pod == nil)
        #expect(workspace.saved == nil)
        #expect(workspace.verifiedPodKeyFingerprint == nil)
        #expect(workspace.strayPods.isEmpty)
        #expect(await transport.watchdogPutBodies.isEmpty)
    }
}
