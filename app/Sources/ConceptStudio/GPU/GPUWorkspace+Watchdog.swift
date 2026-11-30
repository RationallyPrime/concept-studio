import ConceptCore
import Foundation

@MainActor
extension GPUWorkspace {
    nonisolated static let maxWatchdogIdleMinutes = 10080

    nonisolated static func normalizedIdleMinutes(_ value: Int) -> Int {
        min(maxWatchdogIdleMinutes, max(1, value))
    }

    var hasPendingOutputsCustody: Bool {
        resultNeedsSaving || resultUnsettled || (hasRunningPod && saved?.adoptedOutputsUnsettled == true)
    }

    var podCloudConflict: Bool {
        if let cached = saved?.cloud, let live = verifiedPodCloud, cached != live { return true }
        return false
    }

    var podCloud: GPUCloud? {
        guard !podCloudConflict else { return nil }
        return verifiedPodCloud ?? pod?.resolvedCloud ?? saved?.cloud
    }

    var podUsesPodEnvKey: Bool {
        agentHasPodEnvKey || watchdogStatus?.stopCredentialSource == "pod_env"
    }

    var podTrustsRunPodKey: Bool {
        guard !demoMode, hasRunningPod, !podCloudConflict,
              verifiedPodKeyFingerprint == runpodKeyFingerprint, !runpodKeyFingerprint.isEmpty,
              verifiedPodCloud == .secure,
              StudioSession.isVettedPodImage(verifiedPodImage) else { return false }
        return true
    }

    var podWatchdogArmed: Bool {
        hasRunningPod && agentSupportsWatchdog && watchdogStatus?.armed == true
    }

    var podCanSelfStop: Bool {
        podWatchdogArmed && watchdogStatus?.canSelfStopPod == true
    }

    var podWatchdogPolicyMatches: Bool {
        guard let status = watchdogStatus, let policy = desiredWatchdogPolicy else { return false }
        return Self.watchdogStatusMatchesAuthorizedPolicy(status, policy: policy)
    }

    var podWatchdogProtectsOffline: Bool {
        guard !demoMode, podWatchdogArmed, podCanSelfStop, podWatchdogPolicyMatches else { return false }
        if podUsesPodEnvKey { return true }
        return podTrustsRunPodKey && acknowledgedWatchdogKeyFingerprint == runpodKeyFingerprint
    }

    var watchdogProtection: PodWatchdogProtection {
        if demoMode { return .demoSimulated }
        guard hasRunningPod else { return .connecting }
        if podWatchdogProtectsOffline { return .cloudProtected }
        guard agentReadyAt != nil, agentHealthCheckedRevision == agentStartRevision else { return .connecting }
        guard agentSupportsWatchdog else { return .olderImageMacEnforced }
        if !podUsesPodEnvKey, !podTrustsRunPodKey {
            if podCloud == .community || verifiedPodCloud == .community { return .communityCloudMacEnforced }
            if verifiedPodCloud == .secure, !StudioSession.isVettedPodImage(verifiedPodImage) {
                return .unverifiedImageMacEnforced
            }
            return .unknownCloudMacEnforced
        }
        if podWatchdogArmed, podCanSelfStop, !podWatchdogPolicyMatches { return .policySyncPending }
        if watchdogSyncError != nil { return .armingFailed }
        return .connecting
    }

    var trainingBudgetProtectionNote: String {
        if demoMode { return PodWatchdogProtection.demoSimulated.summary }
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
        let normalizedIdle = Self.normalizedIdleMinutes(idleMinutes)
        return PodWatchdogPolicy(
            budgetUSD: budgetUSD,
            hourlyRateUSD: hourlyRate,
            idleMinutes: normalizedIdle,
            keepRunningWhenIdle: keepsRunningWhenIdle,
            outputsUnsettled: hasPendingOutputsCustody,
            podID: pod.id,
            expectsSelfStop: podUsesPodEnvKey || runpodAPIKeyForWatchdog != nil
        )
    }

    private var runpodAPIKeyForWatchdog: String? {
        guard podTrustsRunPodKey, !podUsesPodEnvKey,
              let key = (provider as? RunPodProvider)?.key, !key.isEmpty else { return nil }
        return key
    }

    var wasPodWatchdogSelfStopArmed: Bool {
        podWatchdogProtectsOffline || saved?.podWatchdogSelfStopArmed == true
    }

    func recordVerifiedProviderPod(_ status: RentedPod, keyFingerprint: String) {
        guard !keyFingerprint.isEmpty else { return }
        verifiedPodKeyFingerprint = keyFingerprint
        verifiedPodCloud = status.resolvedCloud
        verifiedPodImage = status.image
        if saved?.cloud == nil, let resolved = status.resolvedCloud { saved?.cloud = resolved }
        if saved?.runpodKey != keyFingerprint { saved?.runpodKey = keyFingerprint }
    }

    func confirmWatchdogStoppedIfTriggered() {
        guard let trigger = lastWatchdogTrigger, trigger.stage != .providerConfirmedStopped else { return }
        let confirmed = PodWatchdogTrigger(
            reason: trigger.reason,
            triggeredAt: trigger.triggeredAt,
            stage: .providerConfirmedStopped,
            stopAttemptError: trigger.stopAttemptError
        )
        lastWatchdogTrigger = confirmed
        saved?.lastWatchdogTrigger = confirmed
    }

    func notePodStoppedExternally(wasSelfStopArmed: Bool, costUncertain: Bool) {
        confirmWatchdogStoppedIfTriggered()
        if let trigger = lastWatchdogTrigger {
            message = trigger.summary
            trainingState = "stopped"
        } else if wasSelfStopArmed {
            let billingNote = costUncertain
                ? " Final GPU spend could not be verified exactly while this Mac was offline; "
                + "check RunPod billing for exact charges."
                : ""
            message = "This cloud GPU stopped while ConceptStudio was away (likely stopped by its "
                + "cloud-GPU watchdog at the spending or idle limit). "
                + "Workspace files remain; storage charges continue." + billingNote
            trainingState = "stopped"
        }
    }

    nonisolated static func watchdogStatusMatchesAuthorizedPolicy(
        _ status: PodWatchdogStatus, policy: PodWatchdogPolicy
    ) -> Bool {
        guard status.armed, status.state == "armed",
              let remoteBudget = status.budgetUSD, remoteBudget.isFinite, remoteBudget > 0,
              let remoteIdle = status.idleMinutes else { return false }
        let budgetOK = remoteBudget <= policy.budgetUSD + 0.0001
        let idleOK = policy.keepRunningWhenIdle || (!status.keepRunningWhenIdle && remoteIdle <= policy.idleMinutes)
        let custodyOK = !policy.outputsUnsettled || status.outputsUnsettled
        return budgetOK && idleOK && custodyOK
    }

    nonisolated static func watchdogStatusNeedsCorrection(
        _ status: PodWatchdogStatus, policy: PodWatchdogPolicy
    ) -> Bool {
        guard status.armed, status.state == "armed",
              let remoteBudget = status.budgetUSD,
              let remoteIdle = status.idleMinutes else { return true }
        if abs(remoteBudget - policy.budgetUSD) > 0.0001 { return true }
        if let remoteRate = status.hourlyRateUSD, abs(remoteRate - policy.hourlyRateUSD) > 0.0001 { return true }
        if remoteIdle != policy.idleMinutes { return true }
        if status.keepRunningWhenIdle != policy.keepRunningWhenIdle { return true }
        if status.outputsUnsettled != policy.outputsUnsettled { return true }
        return false
    }

    func probeAndSyncWatchdog(for startRevision: Int, forceRearm: Bool = false) async {
        guard hasRunningPod, startRevision == agentStartRevision, let agent else { return }
        if agentHealthCheckedRevision != startRevision {
            do {
                let health = try await agent.health()
                guard startRevision == agentStartRevision, hasRunningPod else { return }
                agentSupportsWatchdog = health.watchdog
                agentHasPodEnvKey = health.watchdogPodKey
                agentHealthCheckedRevision = startRevision
                if !agentSupportsWatchdog {
                    watchdogStatus = nil
                    watchdogSyncError = nil
                    watchdogStateSettledRevision = startRevision
                    saved?.podWatchdogSelfStopArmed = false
                    return
                }
            } catch {
                return
            }
        }
        guard agentReadyAt != nil, agentSupportsWatchdog else { return }
        if !forceRearm {
            do {
                let current = try await agent.watchdogStatus()
                guard startRevision == agentStartRevision, hasRunningPod else { return }
                reconcileAdoptedWatchdog(current)
                applyWatchdogStatus(current, startRevision: startRevision)
                if current.state == "stopping" || (current.state == "triggered" && current.stopConfirmed) {
                    return
                }
                if current.state == "triggered", !shouldRearmDeclinedTrigger(current) {
                    await enforcePodWatchdogTriggerIfNeeded(current)
                    return
                }
            } catch {
                watchdogSyncError = error.localizedDescription
                return
            }
        }
        guard let policy = desiredWatchdogPolicy else { return }
        let sendKey = needsRunPodKeyTransmission()
        let resetIdle = watchdogNeedsIdleReset || appWorkInFlight > 0 || isBusy
            || (watchdogStatus?.state == "triggered" && watchdogStatus?.triggeredReason == "idle_timeout_reached")
        let policyDrifted = watchdogStatus.map { Self.watchdogStatusNeedsCorrection($0, policy: policy) } ?? true
        let needsSync = forceRearm || policyDrifted || sendKey || lastSyncedWatchdogPolicy != policy || resetIdle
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

    private func needsRunPodKeyTransmission() -> Bool {
        guard runpodAPIKeyForWatchdog != nil else { return false }
        guard let status = watchdogStatus else { return true }
        if !status.canSelfStopPod { return true }
        if status.stopCredentialSource == "client",
           acknowledgedWatchdogKeyFingerprint != runpodKeyFingerprint { return true }
        return false
    }

    private func shouldRearmDeclinedTrigger(_ status: PodWatchdogStatus) -> Bool {
        guard status.state == "triggered", !status.stopConfirmed, let policy = desiredWatchdogPolicy else {
            return false
        }
        switch status.triggeredReason {
        case "idle_timeout_reached":
            return policy.keepRunningWhenIdle || policy.outputsUnsettled || appWorkInFlight > 0 || isBusy
        case "budget_cap_reached":
            return policy.budgetUSD > status.estimatedSpentUSD + 0.0001
        default:
            return false
        }
    }

    private func reconcileAdoptedWatchdog(_ status: PodWatchdogStatus) {
        guard var saved, saved.adoptedPendingWatchdogReconcile else { return }
        if status.armed || status.isStoppingOrTriggered {
            if let remoteBudget = status.budgetUSD, remoteBudget.isFinite, remoteBudget > 0 {
                saved.budget = min(saved.budget, remoteBudget)
                budget = saved.budget
            }
            if status.estimatedSpentUSD.isFinite, status.estimatedSpentUSD > estimatedPodCost {
                saved.accruedGPUCostUSD = status.estimatedSpentUSD
                saved.lastObservedGPUCostUSD = max(saved.lastObservedGPUCostUSD ?? 0, status.estimatedSpentUSD)
                saved.started = Date()
            }
            if status.outputsUnsettled { saved.adoptedOutputsUnsettled = true }
            if let remoteIdle = status.idleMinutes {
                let tighterIdle = min(Self.normalizedIdleMinutes(idleMinutes), Self.normalizedIdleMinutes(remoteIdle))
                saved.idleMinutes = tighterIdle
                idleMinutes = tighterIdle
            }
        }
        saved.adoptedPendingWatchdogReconcile = false
        self.saved = saved
        persist()
    }

    private func pushWatchdogPolicy(
        _ policy: PodWatchdogPolicy, for startRevision: Int, sendKey: Bool, resetIdle: Bool
    ) async {
        guard startRevision == agentStartRevision, hasRunningPod, let agent else { return }
        let apiKey = sendKey ? runpodAPIKeyForWatchdog : nil
        let request = PodWatchdogRequest(
            enabled: true,
            budgetUSD: policy.budgetUSD,
            spentBeforeArmUSD: max(0, estimatedPodCost),
            hourlyRateUSD: policy.hourlyRateUSD,
            idleMinutes: policy.idleMinutes,
            keepRunningWhenIdle: policy.keepRunningWhenIdle,
            outputsUnsettled: policy.outputsUnsettled,
            podID: policy.podID,
            runpodAPIKey: apiKey,
            resetIdle: resetIdle
        )
        do {
            let updated = try await agent.configureWatchdog(request)
            guard startRevision == agentStartRevision, hasRunningPod else { return }
            if apiKey != nil, updated.canSelfStopPod, updated.stopCredentialSource == "client" {
                acknowledgedWatchdogKeyFingerprint = runpodKeyFingerprint
            }
            applyWatchdogStatus(updated, startRevision: startRevision)
            lastSyncedWatchdogPolicy = policy
            if resetIdle { watchdogNeedsIdleReset = false }
            watchdogSyncError = nil
            if updated.state == "triggered", !updated.stopConfirmed {
                await enforcePodWatchdogTriggerIfNeeded(updated)
            }
        } catch is PodWatchdogStoppingError {
            if let current = try? await agent.watchdogStatus(), startRevision == agentStartRevision {
                applyWatchdogStatus(current, startRevision: startRevision)
            }
        } catch is PodWatchdogPodIDMismatchError {
            guard startRevision == agentStartRevision, hasRunningPod else { return }
            acknowledgedWatchdogKeyFingerprint = nil
            watchdogSyncError = "Cloud GPU pod identity mismatch; RunPod API key was not accepted."
        } catch {
            guard startRevision == agentStartRevision, hasRunningPod else { return }
            watchdogSyncError = error.localizedDescription
        }
    }

    private func applyWatchdogStatus(_ status: PodWatchdogStatus, startRevision: Int) {
        watchdogStatus = status
        watchdogStateSettledRevision = startRevision
        if status.estimatedSpentUSD.isFinite, status.estimatedSpentUSD > 0 {
            let observedCost = max(saved?.lastObservedGPUCostUSD ?? 0, status.estimatedSpentUSD)
            saved?.lastObservedGPUCostUSD = observedCost
        }
        let protectsOffline = podWatchdogProtectsOffline
        saved?.podWatchdogSelfStopArmed = protectsOffline
        if let reason = status.triggeredReason {
            let stage: PodWatchdogTrigger.Stage = if !hasRunningPod {
                .providerConfirmedStopped
            } else if status.state == "stopping" {
                .stopping
            } else if status.stopConfirmed {
                .stopRequestedByPod
            } else if status.canSelfStopPod || status.stopCredentialSource != "none" || status.stopAttemptError != nil {
                .triggeredRetrying
            } else {
                .triggeredLocalOnly
            }
            let trigger = PodWatchdogTrigger(
                reason: reason,
                triggeredAt: status.triggeredAt,
                stage: stage,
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
        guard hasRunningPod, status.state == "triggered", !status.stopConfirmed,
              let reason = status.triggeredReason else { return }
        let stopForBudget = reason == "budget_cap_reached"
        let stopForIdle = reason == "idle_timeout_reached" && !keepsRunningWhenIdle
            && !isBusy && appWorkInFlight == 0 && !hasPendingOutputsCustody
        guard stopForBudget || stopForIdle else { return }
        await stopEverything(discardingPendingResult: stopForBudget)
        if !hasRunningPod {
            confirmWatchdogStoppedIfTriggered()
            if let trigger = lastWatchdogTrigger { message = trigger.summary }
        }
    }
}
