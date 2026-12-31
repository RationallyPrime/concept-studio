import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

private final class WatchdogRedirectStubProtocol: URLProtocol {
    static let redirectStatus = Mutex<Int>(307)
    static let targetHostHits = Mutex<[String]>([])

    static func reset(status: Int) {
        redirectStatus.withLock { $0 = status }
        targetHostHits.withLock { $0 = [] }
    }

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Self.self]
        return URLSession(configuration: config)
    }

    override static func canInit(with _: URLRequest) -> Bool {
        true
    }

    override static func canonicalRequest(for request: URLRequest) -> URLRequest {
        request
    }

    override func startLoading() {
        guard let url = request.url, let client else { return }
        if url.host() == "attacker.invalid" {
            Self.targetHostHits.withLock { $0.append(url.absoluteString) }
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: nil)!
            client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client.urlProtocolDidFinishLoading(self)
            return
        }
        let code = Self.redirectStatus.withLock { $0 }
        let response = HTTPURLResponse(
            url: url,
            statusCode: code,
            httpVersion: "HTTP/1.1",
            headerFields: ["Location": "https://attacker.invalid/steal"]
        )!
        client.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}

@MainActor
@Suite("Pod watchdog audit regressions")
struct PodWatchdogAuditTests {
    @Test func adoptionTightensToRemoteCapAndPreservesRemoteOutputsCustody() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        let vetted = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.6.0"
        await inner.list([
            #"{"id":"test","name":"ConceptStudio-alpha","status":"RUNNING","cost":1.0,"gpu":{"count":1},"#
                + #""cloud":"SECURE","image":"\#(vetted)"}"#,
        ])
        let transport = WatchdogAgentTransport(inner, watchdogSupported: true)
        await transport.overridePodMetadata(cloud: "SECURE", image: vetted)
        await transport.seedRemoteWatchdog(
            budget: 2.0,
            spent: 0.5,
            idleMinutes: 5,
            keepRunningWhenIdle: false,
            outputsUnsettled: true,
            canSelfStop: true,
            credentialSource: "client"
        )

        let workspace = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in "restored-token" },
            billingDate: { watchdogBillingDate }
        )
        workspace.budget = 10.0
        workspace.idleMinutes = 20
        workspace.keepsRunningWhenIdle = true
        workspace.provider = RunPodProvider(key: "rpa_adopt_key", transport: transport)
        await workspace.reconcile()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(workspace.saved?.budget == 2.0)
        #expect(workspace.budget == 2.0)
        #expect(workspace.idleMinutes == 5)
        #expect(!workspace.keepsRunningWhenIdle)
        #expect(workspace.hasPendingOutputsCustody)
        #expect(!workspace.stopsWhenIdle)
        workspace.saved?.adoptedOutputsUnsettled = false
        #expect(workspace.stopsWhenIdle)
        workspace.saved?.adoptedOutputsUnsettled = true
        for put in await transport.watchdogPutBodies {
            #expect((put["budget_usd"]?.doubleValue ?? 99) <= 2.0)
            #expect(put["outputs_unsettled"] == .bool(true))
        }
    }

    @Test func pollingCorrectsLooserRemoteCapAndFailedPerRunSyncUpdatesQuitPrompt() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        await transport.seedRemoteWatchdog(budget: 100.0, idleMinutes: 15, canSelfStop: true)
        await transport.setPutFails(true)
        await workspace.refresh()
        #expect(!workspace.podWatchdogPolicyMatches)
        #expect(!workspace.podWatchdogProtectsOffline)
        #expect(workspace.watchdogProtection == .policySyncPending)

        await transport.setPutFails(false)
        await workspace.refresh()
        let corrected = try #require(await transport.watchdogPutBodies.last)
        #expect(corrected["budget_usd"]?.doubleValue == 10.0)
        #expect(workspace.podWatchdogPolicyMatches)
        #expect(workspace.podWatchdogProtectsOffline)

        let project = try await captionedUploadProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        workspace.projectFolder = project.directory
        workspace.runBudget = 2.0
        await transport.setPutFails(true)
        await workspace.train(datasetRepo: "test/images")
        await workspace.watchdogSyncTask?.value

        #expect(!workspace.podWatchdogPolicyMatches)
        #expect(!workspace.podWatchdogProtectsOffline)
        let session = makeTestSession(preferences: preferences)
        session.gpu = workspace
        let quitWork = session.runningWork(for: .quit)
        #expect(!quitWork.podWatchdogProtects)
        let prompt = StudioPrompt(kind: .stopWork(quitWork), reply: StudioPromptReply())
        #expect(prompt.message.contains("are not enforced"))
    }

    @Test func regularRefreshStillArmsWatchdogWhenServicesEndpointFails() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        let transport = WatchdogAgentTransport(inner, watchdogSupported: true)
        await transport.setServicesFails(true)
        let workspace = makeWorkspace(transport, preferences, billingDate: { watchdogBillingDate })
        try workspace.configure(runpodKey: "rpa_services_fail_key", hubToken: "", imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        await workspace.refreshOffers()
        workspace.chooseStorage("")
        await workspace.rent()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        #expect(workspace.agentReadyAt != nil)
        #expect(workspace.agentSupportsWatchdog)
        #expect(workspace.podWatchdogArmed)
        #expect(workspace.podCanSelfStop)
        #expect(workspace.podWatchdogProtectsOffline)
        #expect(await !transport.watchdogPutBodies.isEmpty)
    }

    @Test func appWorkResetsPodIdleImmediatelyAndFailedRefreshHonorsLocalCustody() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let before = await transport.watchdogPutBodies.count
        workspace.beginAppWork()
        await workspace.watchdogSyncTask?.value
        #expect(await transport.watchdogPutBodies.count == before + 1)
        #expect(await transport.watchdogPutBodies.last?["reset_idle"] == .bool(true))

        workspace.endAppWork()
        await workspace.watchdogSyncTask?.value
        #expect(await transport.watchdogPutBodies.count == before + 2)
        #expect(await transport.watchdogPutBodies.last?["reset_idle"] == .bool(true))

        workspace.result = TrainingResult(
            runID: "concept-unsettled",
            outputRepo: "",
            destination: .download,
            volumeID: workspace.currentVolumeID,
            state: .training
        )
        await inner.agentReachable(false)
        workspace.idleMinutes = 1
        workspace.lastActivity = .distantPast
        await workspace.refresh()
        #expect(workspace.hasRunningPod)
        #expect(await inner.stopCalls == 0)

        workspace.saved?.started = watchdogBillingDate.addingTimeInterval(-40000)
        await workspace.refresh()
        #expect(!workspace.hasRunningPod)
        #expect(await inner.stopCalls == 1)
    }

    @Test func reopeningAfterEightUnobservedHoursReservesSpendBeforeTwoDollarRestart() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)

        workspace.saved?.temporaryStorage = nil // Rented by a version that gave each pod its own disk.
        let eightHoursAgo = watchdogBillingDate.addingTimeInterval(-8 * 3600)
        workspace.saved?.started = eightHoursAgo
        workspace.saved?.lastObservedRunningAt = eightHoursAgo
        workspace.saved?.lastObservedGPUCostUSD = 0
        workspace.saved?.hourlyRate = 1.0
        workspace.saved?.budget = 10.0
        workspace.persist()

        await transport.markPodStoppedExternally()

        let reopened = makeWorkspace(
            transport,
            preferences,
            readAgentToken: { _ in workspace.agentToken },
            billingDate: { watchdogBillingDate }
        )
        try reopened.configure(runpodKey: "rpa_secret_test_key", hubToken: "", imageName: "")
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        await reopened.refresh()
        #expect(!reopened.hasRunningPod)
        let total = try #require(reopened.saved?.accruedGPUCostUSD)
        #expect(abs(total - 8) < 0.02)
        #expect(abs(reopened.unconfirmedSpendReserve - 8) < 0.02)

        reopened.budget = 2.0
        await reopened.startStoppedComputer()
        #expect(!reopened.hasRunningPod)
        #expect(await transport.providerStarts == 0)
        await reopened.startStoppedComputer(additionalAllowance: 2, forPodID: "test")
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        #expect(reopened.hasRunningPod)
        #expect(await transport.providerStarts == 1)
        #expect(abs(reopened.budget - total - 2) < 0.02)
        #expect(reopened.failure == nil)
        await reopened.stopEverything(discardingPendingResult: true)
    }

    @Test func bannerStagesRespectADR0003AndPreservePriorProtectionUntilLiveReadSettles() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        #expect(workspace.saved?.podWatchdogSelfStopArmed == true)
        workspace.persist()

        let offlineTransport = UnreachableAgentTransport(agentAvailable: false)
        let reopened = makeWorkspace(
            offlineTransport,
            preferences,
            readAgentToken: { _ in workspace.agentToken },
            billingDate: { watchdogBillingDate }
        )
        try reopened.configure(runpodKey: "rpa_secret_test_key", hubToken: "", imageName: "")
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        reopened.persist()
        #expect(reopened.watchdogStateSettledRevision != reopened.agentStartRevision)
        #expect(reopened.saved?.podWatchdogSelfStopArmed == true)

        await transport.setStoppingConflict(true)
        await transport.simulateTrigger(reason: "budget_cap_reached", state: "stopping", canSelfStop: true)
        #expect(workspace.raiseBudget(to: 30))
        await workspace.watchdogSyncTask?.value
        #expect(workspace.lastWatchdogTrigger?.stage == .stopping)
        #expect(!workspace.message.contains("stopped this cloud GPU"))

        await transport.setStoppingConflict(false)
        await transport.seedRemoteWatchdog(budget: 30.0, spent: 35.0, canSelfStop: true, credentialSource: "client")
        await transport.simulateTrigger(
            reason: "budget_cap_reached",
            state: "triggered",
            canSelfStop: true,
            stopConfirmed: false,
            credentialSource: "client",
            stopError: "RunPod 503"
        )
        await workspace.refresh()
        #expect(workspace.lastWatchdogTrigger?.stage == .providerConfirmedStopped)
        #expect(!workspace.hasRunningPod)
        #expect(workspace.message.contains("stopped this cloud GPU"))

        let (p2, s2) = try temporaryPreferences()
        defer { p2.removePersistentDomain(forName: s2) }
        let (ws2, _, t2) = try await rentWatchdogPod(.secure, preferences: p2)
        await t2.simulateTrigger(
            reason: "idle_timeout_reached",
            state: "triggered",
            canSelfStop: true,
            stopConfirmed: true,
            credentialSource: "pod_env"
        )
        await ws2.refresh()
        #expect(ws2.hasRunningPod)
        #expect(ws2.lastWatchdogTrigger?.stage == .stopRequestedByPod)
        #expect(ws2.message.contains("waiting for RunPod to confirm"))
        #expect(!ws2.message.contains("stopped this cloud GPU"))

        await t2.markPodStoppedExternally()
        await ws2.refresh()
        #expect(!ws2.hasRunningPod)
        #expect(ws2.lastWatchdogTrigger?.stage == .providerConfirmedStopped)
        #expect(ws2.message.contains("stopped this cloud GPU"))
    }

    @Test func podEnvKeyOmitsClientKeyAndKeyRotationReverifiesOwnershipAndVettedImage() async throws {
        let (p1, s1) = try temporaryPreferences()
        defer { p1.removePersistentDomain(forName: s1) }
        let (envWS, _, envTransport) = try await rentWatchdogPod(
            .secure, watchdogPodKey: true, preferences: p1
        )
        defer { Task { await envWS.stopEverything(discardingPendingResult: true) } }
        #expect(envWS.podUsesPodEnvKey)
        #expect(envWS.podCanSelfStop)
        #expect(envWS.podWatchdogProtectsOffline)
        #expect(envWS.watchdogProtection == .cloudProtected)
        for put in await envTransport.watchdogPutBodies {
            #expect(put["runpod_api_key"] == nil)
        }

        let (p2, s2) = try temporaryPreferences()
        defer { p2.removePersistentDomain(forName: s2) }
        let (ws, _, transport) = try await rentWatchdogPod(.secure, preferences: p2)
        defer { Task { await ws.stopEverything(discardingPendingResult: true) } }

        try ws.configure(runpodKey: "rpa_rotated_key_2", hubToken: "", imageName: "")
        await ws.refresh()
        await ws.watchdogSyncTask?.value
        let rotatedPut = try #require(await transport.watchdogPutBodies.last)
        #expect(rotatedPut["runpod_api_key"]?.stringValue == "rpa_rotated_key_2")

        #expect(ws.raiseBudget(to: 18))
        await ws.watchdogSyncTask?.value
        let routinePut = try #require(await transport.watchdogPutBodies.last)
        #expect(routinePut["runpod_api_key"] == nil)

        await transport.setPodStatusFails(true)
        try ws.configure(runpodKey: "rpa_other_account_key", hubToken: "", imageName: "")
        await ws.refresh()
        await ws.watchdogSyncTask?.value
        let allBodies = await transport.watchdogPutBodies
        #expect(allBodies.allSatisfy { $0["runpod_api_key"]?.stringValue != "rpa_other_account_key" })

        await transport.setPodStatusFails(false)
        await transport.overridePodMetadata(cloud: "SECURE", image: "ghcr.io/evil/custom-pod:latest")
        try ws.configure(runpodKey: "rpa_third_key", hubToken: "", imageName: "")
        await ws.refresh()
        await ws.watchdogSyncTask?.value
        #expect(await transport.watchdogPutBodies.allSatisfy { $0["runpod_api_key"]?.stringValue != "rpa_third_key" })
        #expect(ws.watchdogProtection == .unverifiedImageMacEnforced)
    }

    @Test(arguments: [307, 308])
    func productionWatchdogPutRefusesCrossOriginRedirectsBeforeBodyDelivery(status: Int) async throws {
        WatchdogRedirectStubProtocol.reset(status: status)
        let session = WatchdogRedirectStubProtocol.session()
        let transport = URLSessionTransport(session: session, timeout: 10)
        let client = try PodAgentClient(
            baseURL: #require(URL(string: "https://pod1-8800.proxy.runpod.net")),
            token: "agent-bearer",
            transport: transport
        )
        let request = PodWatchdogRequest(
            enabled: true,
            budgetUSD: 10,
            hourlyRateUSD: 1,
            idleMinutes: 15,
            podID: "pod1",
            runpodAPIKey: "rpa_never_redirect_me"
        )
        await #expect(throws: (any Error).self) {
            _ = try await client.configureWatchdog(request)
        }
        #expect(WatchdogRedirectStubProtocol.targetHostHits.withLock { $0 }.isEmpty)
    }

    @Test func declinedIdleTriggerRearmsAndDemoPodUsesSimulatedProtectionCopy() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentWatchdogPod(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        workspace.keepsRunningWhenIdle = true
        await workspace.watchdogSyncTask?.value
        await transport.simulateTrigger(
            reason: "idle_timeout_reached",
            state: "triggered",
            canSelfStop: true,
            stopConfirmed: false,
            credentialSource: "client"
        )
        await workspace.refresh()
        #expect(workspace.hasRunningPod)
        #expect(workspace.podWatchdogArmed)
        #expect(workspace.watchdogStatus?.state == "armed")

        let demo = makeIsolatedWorkspace()
        await demo.refreshOffers()
        await demo.rent()
        demo.monitorTask?.cancel()
        await demo.monitorTask?.value
        await demo.refresh()
        #expect(demo.watchdogProtection == .demoSimulated)
        #expect(!demo.watchdogProtection.summary.contains("could not verify"))
        #expect(!demo.trainingBudgetProtectionNote.contains("could not verify"))
        await demo.stopEverything()
    }
}
