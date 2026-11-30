import ConceptCore
import Foundation

struct AgentHealth: Decodable, Equatable, Sendable {
    let watchdog: Bool

    enum CodingKeys: String, CodingKey {
        case watchdog
    }

    init(watchdog: Bool = false) {
        self.watchdog = watchdog
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        watchdog = try values.decodeIfPresent(Bool.self, forKey: .watchdog) ?? false
    }
}

struct PodWatchdogRequest: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let enabled: Bool
    var budgetUSD: Double?
    var spentBeforeArmUSD: Double?
    var hourlyRateUSD: Double?
    var idleMinutes: Int?
    var keepRunningWhenIdle: Bool?
    var outputsUnsettled: Bool?
    var podID: String?
    var runpodAPIKey: String?
    var resetIdle: Bool?

    var description: String {
        "PodWatchdogRequest(enabled: \(enabled), budgetUSD: \(String(describing: budgetUSD)), "
            + "podID: \(String(describing: podID)), hasRunPodAPIKey: \(runpodAPIKey != nil))"
    }

    var debugDescription: String {
        description
    }

    func jsonObject() -> JSONObject {
        var body: JSONObject = ["enabled": .bool(enabled)]
        guard enabled else { return body }
        if let budgetUSD { body["budget_usd"] = .double(budgetUSD) }
        if let spentBeforeArmUSD { body["spent_before_arm_usd"] = .double(spentBeforeArmUSD) }
        if let hourlyRateUSD { body["hourly_rate_usd"] = .double(hourlyRateUSD) }
        if let idleMinutes { body["idle_minutes"] = .int(idleMinutes) }
        if let keepRunningWhenIdle { body["keep_running_when_idle"] = .bool(keepRunningWhenIdle) }
        if let outputsUnsettled { body["outputs_unsettled"] = .bool(outputsUnsettled) }
        if let podID, !podID.isEmpty { body["pod_id"] = .string(podID) }
        if let runpodAPIKey, !runpodAPIKey.isEmpty { body["runpod_api_key"] = .string(runpodAPIKey) }
        if let resetIdle { body["reset_idle"] = .bool(resetIdle) }
        return body
    }
}

struct PodWatchdogStatus: Decodable, Equatable, Sendable {
    let armed: Bool
    let state: String
    let budgetUSD: Double?
    let spentBeforeArmUSD: Double?
    let hourlyRateUSD: Double?
    let estimatedSpentUSD: Double
    let remainingUSD: Double?
    let idleSeconds: Double
    let idleMinutes: Int?
    let keepRunningWhenIdle: Bool
    let outputsUnsettled: Bool
    let podID: String?
    let canSelfStopPod: Bool
    let triggeredReason: String?
    let triggeredAt: Date?
    let stopAttemptError: String?

    enum CodingKeys: String, CodingKey {
        case armed, state
        case budgetUSD = "budget_usd"
        case spentBeforeArmUSD = "spent_before_arm_usd"
        case hourlyRateUSD = "hourly_rate_usd"
        case estimatedSpentUSD = "estimated_spent_usd"
        case remainingUSD = "remaining_usd"
        case idleSeconds = "idle_seconds"
        case idleMinutes = "idle_minutes"
        case keepRunningWhenIdle = "keep_running_when_idle"
        case outputsUnsettled = "outputs_unsettled"
        case podID = "pod_id"
        case canSelfStopPod = "can_self_stop_pod"
        case triggeredReason = "triggered_reason"
        case triggeredAt = "triggered_at"
        case stopAttemptError = "stop_attempt_error"
    }

    init(
        armed: Bool = false,
        state: String = "disarmed",
        budgetUSD: Double? = nil,
        spentBeforeArmUSD: Double? = nil,
        hourlyRateUSD: Double? = nil,
        estimatedSpentUSD: Double = 0,
        remainingUSD: Double? = nil,
        idleSeconds: Double = 0,
        idleMinutes: Int? = nil,
        keepRunningWhenIdle: Bool = false,
        outputsUnsettled: Bool = false,
        podID: String? = nil,
        canSelfStopPod: Bool = false,
        triggeredReason: String? = nil,
        triggeredAt: Date? = nil,
        stopAttemptError: String? = nil
    ) {
        self.armed = armed
        self.state = state
        self.budgetUSD = budgetUSD
        self.spentBeforeArmUSD = spentBeforeArmUSD
        self.hourlyRateUSD = hourlyRateUSD
        self.estimatedSpentUSD = estimatedSpentUSD
        self.remainingUSD = remainingUSD
        self.idleSeconds = idleSeconds
        self.idleMinutes = idleMinutes
        self.keepRunningWhenIdle = keepRunningWhenIdle
        self.outputsUnsettled = outputsUnsettled
        self.podID = podID
        self.canSelfStopPod = canSelfStopPod
        self.triggeredReason = triggeredReason
        self.triggeredAt = triggeredAt
        self.stopAttemptError = stopAttemptError
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        armed = try values.decode(Bool.self, forKey: .armed)
        state = try values.decode(String.self, forKey: .state)
        budgetUSD = try values.decodeIfPresent(Double.self, forKey: .budgetUSD)
        spentBeforeArmUSD = try values.decodeIfPresent(Double.self, forKey: .spentBeforeArmUSD)
        hourlyRateUSD = try values.decodeIfPresent(Double.self, forKey: .hourlyRateUSD)
        estimatedSpentUSD = try values.decodeIfPresent(Double.self, forKey: .estimatedSpentUSD) ?? 0
        remainingUSD = try values.decodeIfPresent(Double.self, forKey: .remainingUSD)
        idleSeconds = try values.decodeIfPresent(Double.self, forKey: .idleSeconds) ?? 0
        idleMinutes = try values.decodeIfPresent(Int.self, forKey: .idleMinutes)
        keepRunningWhenIdle = try values.decodeIfPresent(Bool.self, forKey: .keepRunningWhenIdle) ?? false
        outputsUnsettled = try values.decodeIfPresent(Bool.self, forKey: .outputsUnsettled) ?? false
        podID = try values.decodeIfPresent(String.self, forKey: .podID)
        canSelfStopPod = try values.decodeIfPresent(Bool.self, forKey: .canSelfStopPod) ?? false
        triggeredReason = try values.decodeIfPresent(String.self, forKey: .triggeredReason)
        let stamp = try values.decodeIfPresent(String.self, forKey: .triggeredAt)
        triggeredAt = stamp.flatMap { try? Date($0, strategy: .iso8601) }
        stopAttemptError = try values.decodeIfPresent(String.self, forKey: .stopAttemptError)
    }

    static let disarmed = PodWatchdogStatus()

    var isStoppingOrTriggered: Bool {
        state == "stopping" || state == "triggered"
    }
}

struct PodWatchdogTrigger: Codable, Equatable, Sendable {
    let reason: String
    let triggeredAt: Date?
    let podStoppedItself: Bool
    let stopAttemptError: String?

    var summary: String {
        let cause = switch reason {
        case "budget_cap_reached": "it reached its spending limit"
        case "idle_timeout_reached": "it sat idle past your idle limit"
        default: "its watchdog triggered (\(reason))"
        }
        if podStoppedItself {
            return "The cloud GPU watchdog stopped this cloud GPU because \(cause)."
        }
        if let stopAttemptError, !stopAttemptError.isEmpty {
            return "The cloud GPU watchdog stopped local services because \(cause), "
                + "but RunPod did not confirm the pod stop (\(stopAttemptError))."
        }
        return "The cloud GPU watchdog stopped local GPU services because \(cause). "
            + "ConceptStudio enforces the cloud GPU stop from this Mac."
    }
}

struct PodWatchdogStoppingError: Error, Sendable {}

struct PodWatchdogPolicy: Equatable, Sendable {
    let budgetUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int
    let keepRunningWhenIdle: Bool
    let outputsUnsettled: Bool
    let podID: String
    let expectsSelfStop: Bool
}

enum PodWatchdogProtection: Equatable, Sendable {
    case cloudProtected
    case communityCloudMacEnforced
    case unknownCloudMacEnforced
    case olderImageMacEnforced
    case armingFailed
    case connecting

    var isCloudProtected: Bool {
        self == .cloudProtected
    }

    var symbol: String {
        isCloudProtected ? "checkmark.shield" : "laptopcomputer"
    }

    var summary: String {
        switch self {
        case .cloudProtected:
            "Protected on the cloud GPU — your spending limit and idle stop still run even if this Mac sleeps."
        case .communityCloudMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Community Cloud runs on independent hosts, so ConceptStudio never sends your RunPod API key "
                + "to it; the cloud GPU still stops local training services on its own."
        case .unknownCloudMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "ConceptStudio could not verify this cloud GPU is on Secure Cloud, so your RunPod API key "
                + "was not sent to it."
        case .olderImageMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Update to a newer pod image for cloud-side protection while this Mac sleeps."
        case .armingFailed:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Cloud-side watchdog could not be armed yet; ConceptStudio will retry automatically."
        case .connecting:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Cloud-side protection arms once the control agent connects."
        }
    }
}

@MainActor
extension GPUWorkspace {
    static let maxWatchdogIdleMinutes = 10080

    var podCloud: GPUCloud? {
        saved?.cloud ?? pod?.resolvedCloud
    }

    var podTrustsRunPodKey: Bool {
        !demoMode && podCloud?.trustsAccountCredentials == true
    }

    var podWatchdogArmed: Bool {
        hasRunningPod && agentSupportsWatchdog && watchdogStatus?.armed == true
    }

    var podCanSelfStop: Bool {
        podWatchdogArmed && watchdogStatus?.canSelfStopPod == true
    }

    var watchdogProtection: PodWatchdogProtection {
        guard hasRunningPod else { return .connecting }
        if podWatchdogArmed, podCanSelfStop { return .cloudProtected }
        guard agentReadyAt != nil, agentHealthCheckedRevision == agentStartRevision else { return .connecting }
        guard agentSupportsWatchdog else { return .olderImageMacEnforced }
        if !podTrustsRunPodKey {
            return podCloud == .community ? .communityCloudMacEnforced : .unknownCloudMacEnforced
        }
        if watchdogSyncError != nil { return .armingFailed }
        return .connecting
    }

    var trainingBudgetProtectionNote: String {
        guard hasRunningPod else {
            return "On Secure Cloud with a current pod image, the cloud GPU enforces your spending limit even if "
                + "this Mac sleeps. On Community Cloud or older images, keep this Mac awake with ConceptStudio open."
        }
        return watchdogProtection.summary
    }

    var effectiveWatchdogBudgetUSD: Double? {
        guard let saved, hasRunningPod, saved.budget.isFinite, saved.budget > 0 else { return nil }
        var cap = saved.budget
        if let run = activeBudgetedRun, let runCap = run.gpuBudgetUSD, runCap.isFinite, runCap > 0 {
            let runStopPodCost = run.podSpendAtStart + max(0, runCap - run.previousGPUCostUSD)
            cap = min(cap, max(0.0001, runStopPodCost))
        }
        return cap
    }

    var desiredWatchdogPolicy: PodWatchdogPolicy? {
        guard let pod, hasRunningPod, let saved, let budgetUSD = effectiveWatchdogBudgetUSD else { return nil }
        let hourlyRate = saved.hourlyRate.isFinite && saved.hourlyRate >= 0 ? saved.hourlyRate : 0
        let clampedIdle = min(Self.maxWatchdogIdleMinutes, max(1, idleMinutes))
        return PodWatchdogPolicy(
            budgetUSD: budgetUSD,
            hourlyRateUSD: hourlyRate,
            idleMinutes: clampedIdle,
            keepRunningWhenIdle: keepsRunningWhenIdle,
            outputsUnsettled: resultNeedsSaving || resultUnsettled,
            podID: pod.id,
            expectsSelfStop: runpodAPIKeyForWatchdog != nil
        )
    }

    private var runpodAPIKeyForWatchdog: String? {
        guard podTrustsRunPodKey, let key = (provider as? RunPodProvider)?.key, !key.isEmpty else { return nil }
        return key
    }

    var wasPodWatchdogSelfStopArmed: Bool {
        podCanSelfStop || saved?.podWatchdogSelfStopArmed == true
    }

    func backfillPodCloud(from status: RentedPod) {
        if saved?.cloud == nil, let resolved = status.resolvedCloud { saved?.cloud = resolved }
    }

    func notePodStoppedExternally(wasSelfStopArmed: Bool) {
        if let trigger = lastWatchdogTrigger {
            message = trigger.summary
            trainingState = "stopped"
        } else if wasSelfStopArmed {
            message = "This cloud GPU stopped while ConceptStudio was away (likely stopped by its "
                + "cloud-GPU watchdog at the spending or idle limit). "
                + "Workspace files remain; storage charges continue."
            trainingState = "stopped"
        }
    }

    func probeAndSyncWatchdog(for startRevision: Int, forceRearm: Bool = false) async {
        guard hasRunningPod, agentReadyAt != nil, startRevision == agentStartRevision, let agent else { return }
        if agentHealthCheckedRevision != startRevision {
            do {
                let health = try await agent.health()
                guard startRevision == agentStartRevision, hasRunningPod else { return }
                agentSupportsWatchdog = health.watchdog
                agentHealthCheckedRevision = startRevision
                if !agentSupportsWatchdog {
                    watchdogStatus = nil
                    watchdogSyncError = nil
                    return
                }
            } catch {
                return
            }
        }
        guard agentSupportsWatchdog else { return }
        if !forceRearm {
            do {
                let current = try await agent.watchdogStatus()
                guard startRevision == agentStartRevision, hasRunningPod else { return }
                applyWatchdogStatus(current)
                if current.isStoppingOrTriggered {
                    await enforcePodWatchdogTriggerIfNeeded(current)
                    return
                }
            } catch {
                watchdogSyncError = error.localizedDescription
                return
            }
        }
        guard let policy = desiredWatchdogPolicy else { return }
        let currentArmed = watchdogStatus?.armed == true
        let sendKey = policy.expectsSelfStop && watchdogStatus?.canSelfStopPod != true
        let resetIdle = watchdogNeedsIdleReset || appWorkInFlight > 0 || isBusy
        let needsSync = forceRearm || !currentArmed || sendKey || lastSyncedWatchdogPolicy != policy || resetIdle
        guard needsSync else { return }
        await pushWatchdogPolicy(policy, for: startRevision, sendKey: sendKey, resetIdle: resetIdle)
    }

    func syncWatchdogNow(forceRearm: Bool = false) async {
        guard hasRunningPod, agentReadyAt != nil else { return }
        await probeAndSyncWatchdog(for: agentStartRevision, forceRearm: forceRearm)
    }

    func scheduleWatchdogSync(forceRearm: Bool = false) {
        guard hasRunningPod, agentReadyAt != nil else { return }
        let previous = watchdogSyncTask
        watchdogSyncTask = Task { [weak self] in
            await previous?.value
            await self?.syncWatchdogNow(forceRearm: forceRearm)
        }
    }

    private func pushWatchdogPolicy(
        _ policy: PodWatchdogPolicy, for startRevision: Int, sendKey: Bool, resetIdle: Bool
    ) async {
        guard startRevision == agentStartRevision, hasRunningPod, let agent else { return }
        let request = PodWatchdogRequest(
            enabled: true,
            budgetUSD: policy.budgetUSD,
            spentBeforeArmUSD: max(0, estimatedPodCost),
            hourlyRateUSD: policy.hourlyRateUSD,
            idleMinutes: policy.idleMinutes,
            keepRunningWhenIdle: policy.keepRunningWhenIdle,
            outputsUnsettled: policy.outputsUnsettled,
            podID: policy.podID,
            runpodAPIKey: sendKey ? runpodAPIKeyForWatchdog : nil,
            resetIdle: resetIdle
        )
        do {
            let updated = try await agent.configureWatchdog(request)
            guard startRevision == agentStartRevision, hasRunningPod else { return }
            applyWatchdogStatus(updated)
            lastSyncedWatchdogPolicy = policy
            if resetIdle { watchdogNeedsIdleReset = false }
            watchdogSyncError = nil
            if updated.isStoppingOrTriggered {
                await enforcePodWatchdogTriggerIfNeeded(updated)
            }
        } catch is PodWatchdogStoppingError {
            if let current = try? await agent.watchdogStatus(), startRevision == agentStartRevision {
                applyWatchdogStatus(current)
            }
        } catch {
            guard startRevision == agentStartRevision, hasRunningPod else { return }
            watchdogSyncError = error.localizedDescription
        }
    }

    private func applyWatchdogStatus(_ status: PodWatchdogStatus) {
        watchdogStatus = status
        saved?.podWatchdogSelfStopArmed = status.armed && status.canSelfStopPod
        if let reason = status.triggeredReason {
            let trigger = PodWatchdogTrigger(
                reason: reason,
                triggeredAt: status.triggeredAt,
                podStoppedItself: status.canSelfStopPod && status.stopAttemptError == nil,
                stopAttemptError: status.stopAttemptError
            )
            lastWatchdogTrigger = trigger
            saved?.lastWatchdogTrigger = trigger
            persist()
            if !isBusy { message = trigger.summary }
        } else if status.state == "armed" {
            lastWatchdogTrigger = nil
            saved?.lastWatchdogTrigger = nil
        }
    }

    private func enforcePodWatchdogTriggerIfNeeded(_ status: PodWatchdogStatus) async {
        guard hasRunningPod, status.state == "triggered", let reason = status.triggeredReason else { return }
        let stopForBudget = reason == "budget_cap_reached"
        let stopForIdle = reason == "idle_timeout_reached" && !keepsRunningWhenIdle
            && !isBusy && appWorkInFlight == 0 && !resultNeedsSaving && !resultUnsettled
        guard stopForBudget || stopForIdle else { return }
        await stopEverything(discardingPendingResult: stopForBudget)
        if !hasRunningPod, let trigger = lastWatchdogTrigger {
            message = trigger.summary
        }
    }
}
