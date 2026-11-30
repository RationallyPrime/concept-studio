import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

private actor WatchdogAgentTransport: HTTPTransport {
    let inner: UnreachableAgentTransport
    private var watchdogSupported: Bool
    private var healthOmitsWatchdog: Bool
    private var status: JSONObject
    private var storedAPIKey: String?
    private var putConflictStopping = false
    private(set) var healthCalls = 0
    private(set) var watchdogGetCalls = 0
    private(set) var watchdogPutBodies: [JSONObject] = []
    private(set) var watchdogDeleteCalls = 0

    init(
        _ inner: UnreachableAgentTransport,
        watchdogSupported: Bool = true,
        healthOmitsWatchdog: Bool = false
    ) {
        self.inner = inner
        self.watchdogSupported = watchdogSupported
        self.healthOmitsWatchdog = healthOmitsWatchdog
        status = Self.disarmedJSON()
    }

    func setStoppingConflict(_ conflict: Bool) {
        putConflictStopping = conflict
    }

    func simulateTrigger(
        reason: String,
        state: String = "triggered",
        canSelfStop: Bool? = nil,
        stopError: String? = nil
    ) {
        status["armed"] = .bool(state == "stopping")
        status["state"] = .string(state)
        status["triggered_reason"] = .string(reason)
        status["triggered_at"] = .string("2026-11-30T03:00:00Z")
        if let canSelfStop { status["can_self_stop_pod"] = .bool(canSelfStop) }
        if let stopError { status["stop_attempt_error"] = .string(stopError) }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        if url.host() != "api.runpod.io", url.host() != "huggingface.co", url.host()?.contains("-8000.") != true {
            let path = url.path()
            if path == "/health" {
                healthCalls += 1
                var body: JSONObject = ["status": .string("ok"), "version": .string("0.6.0")]
                if !healthOmitsWatchdog { body["watchdog"] = .bool(watchdogSupported) }
                return HTTPResponse(status: 200, body: JSONValue.object(body).pythonDumpsData())
            }
            if path == "/watchdog" {
                return try handleWatchdog(request)
            }
        }
        return try await inner.send(request)
    }

    private func handleWatchdog(_ request: URLRequest) throws -> HTTPResponse {
        switch request.httpMethod ?? "GET" {
        case "GET":
            watchdogGetCalls += 1
            return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
        case "DELETE":
            watchdogDeleteCalls += 1
            storedAPIKey = nil
            status = Self.disarmedJSON()
            return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
        case "PUT":
            let rawBody = try #require(request.httpBody)
            let body = try #require(JSONValue(parsing: rawBody).objectValue)
            watchdogPutBodies.append(body)
            if putConflictStopping {
                let err: JSONObject = [
                    "error": .object([
                        "code": .string("watchdog_stopping"),
                        "message": .string("Watchdog stop in progress"),
                    ]),
                ]
                return HTTPResponse(status: 409, body: JSONValue.object(err).pythonDumpsData())
            }
            guard body["enabled"]?.boolValue == true else {
                storedAPIKey = nil
                status = Self.disarmedJSON()
                return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
            }
            if let keyValue = body["runpod_api_key"] {
                let key = keyValue.stringValue ?? ""
                storedAPIKey = key.isEmpty ? nil : key
            }
            let budget = body["budget_usd"]?.doubleValue ?? 0
            let priorSpent = status["estimated_spent_usd"]?.doubleValue ?? 0
            let spent = max(priorSpent, body["spent_before_arm_usd"]?.doubleValue ?? 0)
            status = [
                "armed": .bool(true),
                "state": .string("armed"),
                "budget_usd": .double(budget),
                "spent_before_arm_usd": .double(body["spent_before_arm_usd"]?.doubleValue ?? 0),
                "hourly_rate_usd": .double(body["hourly_rate_usd"]?.doubleValue ?? 0),
                "estimated_spent_usd": .double(spent),
                "remaining_usd": .double(max(0, budget - spent)),
                "idle_seconds": .double(body["reset_idle"]?.boolValue == true ? 0 : 12),
                "idle_minutes": .int(body["idle_minutes"]?.intValue ?? 15),
                "keep_running_when_idle": .bool(body["keep_running_when_idle"]?.boolValue ?? false),
                "outputs_unsettled": .bool(body["outputs_unsettled"]?.boolValue ?? false),
                "pod_id": .string(body["pod_id"]?.stringValue ?? "test"),
                "can_self_stop_pod": .bool(storedAPIKey != nil),
                "triggered_reason": .null,
                "triggered_at": .null,
                "stop_attempt_error": .null,
            ]
            return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
        default:
            return HTTPResponse(status: 405)
        }
    }

    private static func disarmedJSON() -> JSONObject {
        [
            "armed": .bool(false),
            "state": .string("disarmed"),
            "budget_usd": .null,
            "spent_before_arm_usd": .null,
            "hourly_rate_usd": .null,
            "estimated_spent_usd": .double(0),
            "remaining_usd": .null,
            "idle_seconds": .double(0),
            "idle_minutes": .null,
            "keep_running_when_idle": .bool(false),
            "outputs_unsettled": .bool(false),
            "pod_id": .null,
            "can_self_stop_pod": .bool(false),
            "triggered_reason": .null,
            "triggered_at": .null,
            "stop_attempt_error": .null,
        ]
    }
}

@MainActor
@Suite("Pod-side spending-cap and idle watchdog")
struct PodWatchdogTests {
    private func rentCloud(
        _ cloud: GPUCloud,
        watchdogSupported: Bool = true,
        healthOmitsWatchdog: Bool = false,
        preferences: UserDefaults,
        downloader: any FileDownloading = FakeDownloader([:])
    ) async throws -> (GPUWorkspace, UnreachableAgentTransport, WatchdogAgentTransport) {
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        await inner.offerCommunityCloud()
        let transport = WatchdogAgentTransport(
            inner, watchdogSupported: watchdogSupported, healthOmitsWatchdog: healthOmitsWatchdog
        )
        let workspace = makeWorkspace(transport, preferences, downloader: downloader)
        try workspace.configure(runpodKey: "rpa_secret_test_key", hubToken: "", imageName: "test")
        workspace.includeCommunityCloud = true
        workspace.chooseTrainingModel(ungatedModel)
        await workspace.refreshOffers()
        workspace.chooseStorage("")
        workspace.selectedGPU = "\(cloud.rawValue)/test"
        await workspace.rent()
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        return (workspace, inner, transport)
    }

    @Test func secureCloudArmsWatchdogWithKeyAndNeverBakesKeyIntoPodEnv() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentCloud(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let createBody = try #require(await inner.createBodies.first)
        let createData = JSONValue.object(createBody).pythonDumpsData()
        let serializedCreate = try #require(String(data: createData, encoding: .utf8))
        #expect(!serializedCreate.contains("rpa_secret_test_key"))
        #expect(createBody["env"]?.objectValue?["RUNPOD_API_KEY"] == nil)

        #expect(workspace.agentSupportsWatchdog)
        #expect(workspace.podWatchdogArmed)
        #expect(workspace.podCanSelfStop)
        #expect(workspace.watchdogProtection == .cloudProtected)
        #expect(workspace.watchdogProtection.summary.contains("Protected on the cloud GPU"))
        #expect(workspace.trainingBudgetProtectionNote.contains("Protected on the cloud GPU"))

        let firstPut = try #require(await transport.watchdogPutBodies.first)
        #expect(firstPut["enabled"] == .bool(true))
        #expect(firstPut["budget_usd"]?.doubleValue == 10)
        #expect(firstPut["hourly_rate_usd"]?.doubleValue == 1)
        #expect(firstPut["idle_minutes"]?.intValue == 15)
        #expect(firstPut["keep_running_when_idle"] == .bool(false))
        #expect(firstPut["outputs_unsettled"] == .bool(false))
        #expect(firstPut["pod_id"]?.stringValue == "test")
        #expect(firstPut["runpod_api_key"]?.stringValue == "rpa_secret_test_key")
        #expect(firstPut["runpod_stop_url"] == nil)

        let putCountAfterArm = await transport.watchdogPutBodies.count
        await workspace.refresh()
        #expect(await transport.watchdogPutBodies.count == putCountAfterArm)
        #expect(await transport.watchdogGetCalls >= 2)
    }

    @Test func communityCloudArmsWatchdogWithoutKeyAndShowsHonestMacCopy() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentCloud(.community, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(workspace.agentSupportsWatchdog)
        #expect(workspace.podWatchdogArmed)
        #expect(!workspace.podCanSelfStop)
        #expect(workspace.watchdogProtection == .communityCloudMacEnforced)
        #expect(workspace.watchdogProtection.summary.contains("Enforced from this Mac"))
        #expect(workspace.watchdogProtection.summary.contains("Community Cloud"))
        #expect(workspace.watchdogProtection.summary.contains("RunPod API key"))

        let puts = await transport.watchdogPutBodies
        #expect(!puts.isEmpty)
        for put in puts {
            #expect(put["runpod_api_key"] == nil)
            #expect(put["enabled"] == .bool(true))
        }
    }

    @Test(arguments: [true, false])
    func olderImageFallsBackCleanlyToMacEnforcement(omitField: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentCloud(
            .secure, watchdogSupported: false, healthOmitsWatchdog: omitField, preferences: preferences
        )

        #expect(await transport.healthCalls == 1)
        #expect(!workspace.agentSupportsWatchdog)
        #expect(!workspace.podWatchdogArmed)
        #expect(!workspace.podCanSelfStop)
        #expect(await transport.watchdogPutBodies.isEmpty)
        #expect(workspace.watchdogProtection == .olderImageMacEnforced)
        #expect(workspace.watchdogProtection.summary.contains("Enforced from this Mac"))

        workspace.saved?.started = Date().addingTimeInterval(-40000)
        try await workspace.enforceLimits()
        #expect(!workspace.hasRunningPod)
        #expect(await inner.stopCalls == 1)
    }

    @Test func raisingBudgetAndChangingIdleSettingsSyncsLiveWithoutResendingKey() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentCloud(.secure, preferences: preferences)
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        #expect(workspace.raiseBudget(to: 25))
        await workspace.watchdogSyncTask?.value
        let raised = try #require(await transport.watchdogPutBodies.last)
        #expect(raised["budget_usd"]?.doubleValue == 25)
        #expect(raised["runpod_api_key"] == nil)

        workspace.keepsRunningWhenIdle = true
        await workspace.watchdogSyncTask?.value
        let keepRunning = try #require(await transport.watchdogPutBodies.last)
        #expect(keepRunning["keep_running_when_idle"] == .bool(true))
        #expect(keepRunning["runpod_api_key"] == nil)

        workspace.idleMinutes = 0
        await workspace.watchdogSyncTask?.value
        let clampedIdle = try #require(await transport.watchdogPutBodies.last)
        #expect(clampedIdle["idle_minutes"]?.intValue == 1)
    }

    @Test func perRunBudgetAndOutputCustodySyncTightestCapAndSettlement() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let weights = Data("trained weights".utf8)
        let downloader = FakeDownloader([:])
        let (workspace, inner, transport) = try await rentCloud(
            .secure, preferences: preferences, downloader: downloader
        )
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let project = try await captionedUploadProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        workspace.projectFolder = project.directory
        workspace.saved?.accruedGPUCostUSD = 2.0
        workspace.saved?.started = Date()
        #expect(workspace.raiseBudget(to: 20))
        await workspace.watchdogSyncTask?.value

        workspace.runBudget = 3.0
        await workspace.train(datasetRepo: "test/images")
        await workspace.watchdogSyncTask?.value

        let duringRun = try #require(await transport.watchdogPutBodies.last)
        let runCap = try #require(duringRun["budget_usd"]?.doubleValue)
        #expect(runCap >= 4.9 && runCap <= 5.2)
        #expect(duringRun["outputs_unsettled"] == .bool(true))

        #expect(workspace.raiseRunBudget(to: 6.0))
        await workspace.watchdogSyncTask?.value
        let raisedRun = try #require(await transport.watchdogPutBodies.last)
        let raisedCap = try #require(raisedRun["budget_usd"]?.doubleValue)
        #expect(raisedCap >= 7.9 && raisedCap <= 8.2)

        let runID = workspace.runID
        await inner.files([
            RunFile(path: "\(runID)/\(runID).safetensors", size: weights.count, sha256: sha256(weights)),
        ])
        await downloader.serve(["\(runID).safetensors": weights])
        await inner.finish("trainer-aitoolkit", state: "exited")
        await workspace.refresh()
        try await waitUntil { if case .saved = workspace.result?.state { true } else { false } }
        await workspace.watchdogSyncTask?.value

        let afterCollect = try #require(await transport.watchdogPutBodies.last)
        #expect(afterCollect["budget_usd"]?.doubleValue == 20)
        #expect(afterCollect["outputs_unsettled"] == .bool(false))
    }

    @Test(arguments: ["SECURE", "COMMUNITY", nil])
    func reconcileRespectsCloudTrustBoundaryOnAdoption(cloud: String?) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
        let cloudField = cloud.map { #","cloud":"\#($0)""# } ?? ""
        await inner.list([
            #"{"id":"test","name":"ConceptStudio-alpha","status":"RUNNING","cost":1.5,"gpu":{"count":1}"#
                + cloudField + "}",
        ])
        let transport = WatchdogAgentTransport(inner, watchdogSupported: true)
        let workspace = makeWorkspace(transport, preferences, readAgentToken: { _ in "restored-token" })
        try workspace.configure(runpodKey: "rpa_adopt_key", hubToken: "", imageName: "test")
        try await waitUntil { workspace.pod != nil }
        workspace.monitorTask?.cancel()
        await workspace.monitorTask?.value
        await workspace.refresh()
        await workspace.watchdogSyncTask?.value
        defer { Task { await workspace.stopEverything(discardingPendingResult: true) } }

        let put = try #require(await transport.watchdogPutBodies.last)
        if cloud == "SECURE" {
            #expect(put["runpod_api_key"]?.stringValue == "rpa_adopt_key")
            #expect(workspace.podCanSelfStop)
            #expect(workspace.watchdogProtection == .cloudProtected)
        } else {
            #expect(put["runpod_api_key"] == nil)
            #expect(!workspace.podCanSelfStop)
            #expect(workspace.watchdogProtection == (cloud == "COMMUNITY"
                    ? .communityCloudMacEnforced : .unknownCloudMacEnforced))
        }
    }

    @Test func triggeredReasonStoppingConflictDisarmAndRedactionWorkCleanly() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, _, transport) = try await rentCloud(.community, preferences: preferences)

        let redacted = PodWatchdogRequest(enabled: true, budgetUSD: 10, podID: "test", runpodAPIKey: "rpa_super_secret")
        #expect(!redacted.description.contains("rpa_super_secret"))
        #expect(!redacted.debugDescription.contains("rpa_super_secret"))

        let client = try #require(workspace.agent)
        let disarmed = try await client.disarmWatchdog()
        #expect(!disarmed.armed && disarmed.state == "disarmed")
        #expect(await transport.watchdogDeleteCalls == 1)

        await transport.setStoppingConflict(true)
        await transport.simulateTrigger(reason: "budget_cap_reached", state: "stopping", canSelfStop: true)
        #expect(workspace.raiseBudget(to: 30))
        await workspace.watchdogSyncTask?.value
        #expect(workspace.watchdogSyncError == nil)
        #expect(workspace.lastWatchdogTrigger?.reason == "budget_cap_reached")
        #expect(workspace.lastWatchdogTrigger?.summary.contains("spending limit") == true)

        await transport.setStoppingConflict(false)
        await transport.simulateTrigger(
            reason: "budget_cap_reached",
            state: "triggered",
            canSelfStop: false
        )
        await workspace.refresh()
        #expect(!workspace.hasRunningPod)
        #expect(workspace.lastWatchdogTrigger?.reason == "budget_cap_reached")
        #expect(workspace.message.contains("spending limit"))
    }

    @Test func quitPromptCopyAccuratelyReflectsPodSelfStopProtection() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (secureWorkspace, _, _) = try await rentCloud(.secure, preferences: preferences)
        defer { Task { await secureWorkspace.stopEverything(discardingPendingResult: true) } }

        let protectedWork = StudioPrompt.RunningWork(
            hasRunningPod: true,
            hourlyRate: 1.5,
            spent: 0.75,
            offerKeepRunning: true,
            purpose: .quit,
            podWatchdogProtects: secureWorkspace.podWatchdogArmed && secureWorkspace.podCanSelfStop
        )
        let protectedPrompt = StudioPrompt(kind: .stopWork(protectedWork), reply: StudioPromptReply())
        #expect(protectedWork.podWatchdogProtects)
        #expect(protectedPrompt.confirmIsDefault)
        #expect(protectedPrompt.message.contains(StudioMoney.format(1.5)))
        #expect(protectedPrompt.message.contains("keeps your spending limit and idle stop armed"))
        #expect(!protectedPrompt.message.contains("are not enforced"))

        let (commPrefs, commSuite) = try temporaryPreferences()
        defer { commPrefs.removePersistentDomain(forName: commSuite) }
        let (communityWorkspace, _, _) = try await rentCloud(.community, preferences: commPrefs)
        defer { Task { await communityWorkspace.stopEverything(discardingPendingResult: true) } }

        let communityWork = StudioPrompt.RunningWork(
            hasRunningPod: true,
            hourlyRate: 0.5,
            spent: 0.1,
            offerKeepRunning: true,
            purpose: .quit,
            podWatchdogProtects: communityWorkspace.podWatchdogArmed && communityWorkspace.podCanSelfStop
        )
        let communityPrompt = StudioPrompt(kind: .stopWork(communityWork), reply: StudioPromptReply())
        #expect(!communityWork.podWatchdogProtects)
        #expect(communityPrompt.confirmIsDefault)
        #expect(communityPrompt.message.contains("are not enforced"))
    }

    @Test func relaunchReconnectsWatchdogAndExplainsPodStoppedWhileAway() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let (workspace, inner, transport) = try await rentCloud(.secure, preferences: preferences)
        #expect(workspace.podCanSelfStop)
        workspace.persist()

        let reopened = makeWorkspace(transport, preferences, readAgentToken: { _ in workspace.agentToken })
        try reopened.configure(runpodKey: "rpa_secret_test_key", hubToken: "", imageName: "test")
        reopened.monitorTask?.cancel()
        await reopened.monitorTask?.value
        await reopened.refresh()
        await reopened.watchdogSyncTask?.value
        #expect(reopened.podWatchdogArmed && reopened.podCanSelfStop)
        #expect(reopened.watchdogProtection == .cloudProtected)

        let stopURL = try #require(URL(string: "https://api.runpod.io/v2/pods/test/action"))
        var stopPost = URLRequest(url: stopURL)
        stopPost.httpMethod = "POST"
        stopPost.httpBody = Data(#"{"action":"stop"}"#.utf8)
        _ = try await inner.send(stopPost)

        await reopened.refresh()
        #expect(!reopened.hasRunningPod)
        #expect(reopened.message.contains("cloud-GPU watchdog"))
    }
}
