import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

let watchdogBillingDate = Date(timeIntervalSince1970: 1_800_000_000)

actor WatchdogAgentTransport: HTTPTransport {
    let inner: UnreachableAgentTransport
    private var watchdogSupported: Bool
    private var watchdogPodKey: Bool
    private let renewableHoldSupported: Bool
    private let scopedBudgetsSupported: Bool
    private var healthOmitsWatchdog: Bool
    private var status: JSONObject
    private var storedAPIKey: String?
    private var putConflictStopping = false
    private var putFails = false
    private var servicesFails = false
    private var podStatusFails = false
    private var podCloudOverride: String??
    private var podImageOverride: String??
    private var refusedProviderBearer: String?
    private var delayedReplies: [String: WatchdogResponseGate] = [:]
    private var forcePodStopped = false
    private(set) var providerStarts = 0
    private(set) var healthCalls = 0
    private(set) var watchdogGetCalls = 0
    private(set) var watchdogPutBodies: [JSONObject] = []
    private(set) var watchdogDeleteCalls = 0

    init(
        _ inner: UnreachableAgentTransport,
        watchdogSupported: Bool = true,
        watchdogPodKey: Bool = false,
        healthOmitsWatchdog: Bool = false,
        renewableHoldSupported: Bool = true,
        scopedBudgetsSupported: Bool = true
    ) {
        self.inner = inner
        self.watchdogSupported = watchdogSupported
        self.watchdogPodKey = watchdogPodKey
        self.healthOmitsWatchdog = healthOmitsWatchdog
        self.renewableHoldSupported = renewableHoldSupported
        self.scopedBudgetsSupported = scopedBudgetsSupported
        status = Self.disarmedJSON(watchdogPodKey, renewableHoldSupported, scopedBudgetsSupported)
    }

    func setStoppingConflict(_ conflict: Bool) {
        putConflictStopping = conflict
    }

    func setPutFails(_ fails: Bool) {
        putFails = fails
    }

    func setServicesFails(_ fails: Bool) {
        servicesFails = fails
    }

    func setPodStatusFails(_ fails: Bool) {
        podStatusFails = fails
    }

    func overridePodMetadata(cloud: String?? = nil, image: String?? = nil) {
        if let cloud { podCloudOverride = cloud }
        if let image { podImageOverride = image }
    }

    func markPodStoppedExternally() {
        forcePodStopped = true
    }

    func refuseProviderReads(for key: String) {
        refusedProviderBearer = "Bearer \(key)"
    }

    func delayNextReply(_ method: String, _ path: String) -> WatchdogResponseGate {
        let gate = WatchdogResponseGate()
        delayedReplies["\(method) \(path)"] = gate
        return gate
    }

    func changeRemotePolicy(_ fields: JSONObject) {
        for (key, value) in fields.pairs {
            status[key] = value
        }
    }

    func setOperatorRentalBudget(_ rental: Double) {
        applyBudgets(rental, run: remoteRun)
    }

    func setRemoteRunBudget(id: String, stopAt: Double) {
        applyBudgets(status["rental_budget_usd"]?.doubleValue ?? 0, run: (id, stopAt))
    }

    private var remoteRun: (id: String?, stopAt: Double)? {
        guard let stop = status["run_stop_at_usd"]?.doubleValue else { return nil }
        return (status["run_budget_id"]?.stringValue, stop)
    }

    private func requestedRun(_ body: JSONObject) -> (id: String?, stopAt: Double)? {
        guard let value = body["run_stop_at_usd"] else { return remoteRun }
        return value.doubleValue.map { (body["run_budget_id"]?.stringValue, $0) }
    }

    private func runOwnerChanged(_ body: JSONObject) -> Bool {
        guard let amount = body["run_stop_at_usd"], let id = body["run_budget_id"]?.stringValue else { return false }
        if amount == .null { return remoteRun?.id != id }
        if let expected = body["expected_run_budget_id"] { return remoteRun?.id != expected.stringValue }
        return remoteRun != nil && remoteRun?.id != id
    }

    private func applyBudgets(_ rental: Double, run: (id: String?, stopAt: Double)?) {
        let effective = min(rental, run?.stopAt ?? rental)
        status["budget_usd"] = .double(effective)
        status["remaining_usd"] = .double(max(0, effective - (status["estimated_spent_usd"]?.doubleValue ?? 0)))
        if scopedBudgetsSupported {
            status["rental_budget_usd"] = .double(rental)
            status["run_stop_at_usd"] = run.map { .double($0.stopAt) } ?? .null
            status["run_budget_id"] = run?.id.map(JSONValue.string) ?? .null
        }
    }

    func seedRemoteWatchdog(
        budget: Double,
        spent: Double = 0,
        idleMinutes: Int = 15,
        keepRunningWhenIdle: Bool = false,
        outputsUnsettled: Bool = false,
        canSelfStop: Bool = true,
        credentialSource: String = "client",
        run: (id: String?, stopAt: Double)? = nil
    ) {
        if credentialSource == "client", canSelfStop { storedAPIKey = "existing-key" }
        status = [
            "armed": .bool(true),
            "state": .string("armed"),
            "spent_before_arm_usd": .double(spent),
            "hourly_rate_usd": .double(1.0),
            "estimated_spent_usd": .double(spent),
            "idle_seconds": .double(0),
            "idle_minutes": .int(idleMinutes),
            "keep_running_when_idle": .bool(keepRunningWhenIdle),
            "outputs_unsettled": .bool(outputsUnsettled),
            "pod_id": .string("test"),
            "can_self_stop_pod": .bool(canSelfStop),
            "stop_confirmed": .bool(false),
            "stop_credential_source": .string(credentialSource),
            "triggered_reason": .null,
            "triggered_at": .null,
            "stop_attempt_error": .null,
        ]
        applyBudgets(budget, run: run)
        if renewableHoldSupported { status["renew_output_hold"] = .bool(false) }
    }

    func simulateTrigger(
        reason: String,
        state: String = "triggered",
        canSelfStop: Bool? = nil,
        stopConfirmed: Bool = false,
        credentialSource: String? = nil,
        stopError: String? = nil,
        triggeredAt: String = "2026-11-30T03:00:00Z"
    ) {
        status["armed"] = .bool(state == "stopping")
        status["state"] = .string(state)
        status["triggered_reason"] = .string(reason)
        status["triggered_at"] = .string(triggeredAt)
        status["stop_confirmed"] = .bool(stopConfirmed)
        if let canSelfStop { status["can_self_stop_pod"] = .bool(canSelfStop) }
        if let credentialSource { status["stop_credential_source"] = .string(credentialSource) }
        if let stopError {
            status["stop_attempt_error"] = .string(stopError)
        } else {
            status["stop_attempt_error"] = .null
        }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        let gate = delayedReplies.removeValue(forKey: "\(request.httpMethod ?? "GET") \(url.path())")
        let response = try await reply(to: request, at: url)
        if let gate { await gate.hold() }
        return response
    }

    private func providerReply(to request: URLRequest, at url: URL) async throws -> HTTPResponse {
        if request.httpMethod == "GET", let refusedProviderBearer,
           request.value(forHTTPHeaderField: "Authorization") == refusedProviderBearer {
            return HTTPResponse(status: 403)
        }
        if url.path() == "/v2/billing/pods", request.httpMethod == "GET" {
            return HTTPResponse(status: 200, body: Data(#"{"records":[]}"#.utf8))
        }
        if url.path().hasSuffix("/v2/pods/test/action"),
           let body = request.httpBody,
           let action = (try? JSONValue(parsing: body))?.objectValue?["action"]?.stringValue,
           action == "start" {
            forcePodStopped = false
            providerStarts += 1
        }
        if url.path().hasSuffix("/v2/pods/test"), request.httpMethod == "GET" {
            if podStatusFails { return HTTPResponse(status: 404) }
            let base = try await inner.send(request)
            guard base.status == 200,
                  var obj = (try? JSONValue(parsing: base.body))?.objectValue else { return base }
            if let cloudOverride = podCloudOverride {
                obj["cloud"] = cloudOverride.map(JSONValue.string)
            }
            if let imageOverride = podImageOverride {
                obj["image"] = imageOverride.map(JSONValue.string)
            }
            if forcePodStopped {
                obj["status"] = .string("EXITED")
                obj["runtime"] = .null
            }
            return HTTPResponse(status: 200, body: JSONValue.object(obj).pythonDumpsData())
        }
        return try await inner.send(request)
    }

    private func reply(to request: URLRequest, at url: URL) async throws -> HTTPResponse {
        if url.host() == "api.runpod.io" { return try await providerReply(to: request, at: url) }
        if url.host() != "huggingface.co", url.host()?.contains("-8000.") != true {
            let path = url.path()
            if path == "/health" {
                healthCalls += 1
                var body: JSONObject = ["status": .string("ok"), "version": .string("0.6.0")]
                if !healthOmitsWatchdog {
                    body["watchdog"] = .bool(watchdogSupported)
                    body["watchdog_pod_key"] = .bool(watchdogPodKey)
                    if watchdogSupported, scopedBudgetsSupported { body["watchdog_scoped_budgets"] = .bool(true) }
                    if watchdogSupported, renewableHoldSupported {
                        body["watchdog_renewable_output_hold"] = .bool(true)
                    }
                }
                return HTTPResponse(status: 200, body: JSONValue.object(body).pythonDumpsData())
            }
            if path == "/services", servicesFails {
                return HTTPResponse(status: 503, body: Data(#"{"error":{"code":"internal"}}"#.utf8))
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
            status = Self.disarmedJSON(watchdogPodKey, renewableHoldSupported, scopedBudgetsSupported)
            return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
        case "PUT":
            let rawBody = try #require(request.httpBody)
            let body = try #require(JSONValue(parsing: rawBody).objectValue)
            watchdogPutBodies.append(body)
            if putFails { return HTTPResponse(status: 503) }
            if !renewableHoldSupported, body["renew_output_hold"] != nil { return HTTPResponse(status: 422) }
            if !scopedBudgetsSupported, body["run_stop_at_usd"] != nil || body["allow_rental_budget_increase"] != nil {
                return HTTPResponse(status: 422)
            }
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
                status = Self.disarmedJSON(watchdogPodKey, renewableHoldSupported, scopedBudgetsSupported)
                return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
            }
            if runOwnerChanged(body) {
                return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
            }
            if let keyValue = body["runpod_api_key"] {
                let key = keyValue.stringValue ?? ""
                storedAPIKey = key.isEmpty ? nil : key
            }
            let requested = body["budget_usd"]?.doubleValue ?? 0
            let existing = status["rental_budget_usd"]?.doubleValue ?? requested
            let scoped = body["run_stop_at_usd"] != nil || body["run_budget_id"] != nil
                || body["allow_rental_budget_increase"] != nil
            let rental = scoped && body["allow_rental_budget_increase"] != .bool(true) ? min(existing, requested) :
                requested
            let run = requestedRun(body)
            let priorSpent = status["estimated_spent_usd"]?.doubleValue ?? 0
            let spent = max(priorSpent, body["spent_before_arm_usd"]?.doubleValue ?? 0)
            let source = watchdogPodKey ? "pod_env" : (storedAPIKey != nil ? "client" : "none")
            status = [
                "armed": .bool(true),
                "state": .string("armed"),
                "spent_before_arm_usd": .double(body["spent_before_arm_usd"]?.doubleValue ?? 0),
                "hourly_rate_usd": .double(body["hourly_rate_usd"]?.doubleValue ?? 0),
                "estimated_spent_usd": .double(spent),
                "idle_seconds": .double(body["reset_idle"]?.boolValue == true ? 0 : 12),
                "idle_minutes": .int(body["idle_minutes"]?.intValue ?? 15),
                "keep_running_when_idle": .bool(body["keep_running_when_idle"]?.boolValue ?? false),
                "outputs_unsettled": .bool(body["outputs_unsettled"]?.boolValue ?? false),
                "pod_id": .string(body["pod_id"]?.stringValue ?? "test"),
                "can_self_stop_pod": .bool(source != "none"),
                "stop_confirmed": .bool(false),
                "stop_credential_source": .string(source),
                "triggered_reason": .null,
                "triggered_at": .null,
                "stop_attempt_error": .null,
            ]
            applyBudgets(rental, run: run)
            if renewableHoldSupported {
                status["renew_output_hold"] = .bool(
                    body["outputs_unsettled"] == .bool(true) && body["renew_output_hold"] == .bool(true)
                )
            }
            return HTTPResponse(status: 200, body: JSONValue.object(status).pythonDumpsData())
        default:
            return HTTPResponse(status: 405)
        }
    }

    private static func disarmedJSON(
        _ podEnvKey: Bool, _ renewableHoldSupported: Bool, _ scopedBudgetsSupported: Bool
    ) -> JSONObject {
        var body: JSONObject = [
            "armed": .bool(false),
            "state": .string("disarmed"),
            "budget_usd": .null,
            "spent_before_arm_usd": .double(0),
            "hourly_rate_usd": .null,
            "estimated_spent_usd": .double(0),
            "remaining_usd": .null,
            "idle_seconds": .double(0),
            "idle_minutes": .null,
            "keep_running_when_idle": .bool(false),
            "outputs_unsettled": .bool(false),
            "pod_id": .null,
            "can_self_stop_pod": .bool(false),
            "stop_confirmed": .bool(false),
            "stop_credential_source": .string(podEnvKey ? "pod_env" : "none"),
            "triggered_reason": .null,
            "triggered_at": .null,
            "stop_attempt_error": .null,
        ]
        if renewableHoldSupported { body["renew_output_hold"] = .bool(false) }
        if scopedBudgetsSupported {
            body["rental_budget_usd"] = .null
            body["run_stop_at_usd"] = .null
            body["run_budget_id"] = .null
        }
        return body
    }
}

@MainActor
func rentWatchdogPod(
    _ cloud: GPUCloud,
    watchdogSupported: Bool = true,
    watchdogPodKey: Bool = false,
    healthOmitsWatchdog: Bool = false,
    renewableHoldSupported: Bool = true,
    scopedBudgetsSupported: Bool = true,
    preferences: UserDefaults,
    hubToken: String = "",
    downloader: any FileDownloading = FakeDownloader([:])
) async throws -> (GPUWorkspace, UnreachableAgentTransport, WatchdogAgentTransport) {
    let inner = UnreachableAgentTransport(agentAvailable: true, inferenceReady: true)
    await inner.offerCommunityCloud()
    let transport = WatchdogAgentTransport(
        inner,
        watchdogSupported: watchdogSupported,
        watchdogPodKey: watchdogPodKey,
        healthOmitsWatchdog: healthOmitsWatchdog,
        renewableHoldSupported: renewableHoldSupported,
        scopedBudgetsSupported: scopedBudgetsSupported
    )
    let workspace = makeWorkspace(transport, preferences, downloader: downloader, billingDate: { watchdogBillingDate })
    try workspace.configure(runpodKey: "rpa_secret_test_key", hubToken: hubToken, imageName: "")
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

@MainActor
func connectComputePod(to session: StudioSession, hubToken: String = "") async throws -> UnreachableAgentTransport {
    let (workspace, transport, _) = try await rentWatchdogPod(
        .secure, watchdogPodKey: true, preferences: session.preferences, hubToken: hubToken
    )
    session.gpu = workspace
    let grants = ComputeJobTests.withGrants()
    session.compute.jobs.makeBookmark = grants.makeBookmark
    session.compute.jobs.resolveBookmark = grants.resolveBookmark
    return transport
}
