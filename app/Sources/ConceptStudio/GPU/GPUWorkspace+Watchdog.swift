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
            || (isProductionLease && activeComputeServiceJob?.state == .collecting)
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

    /// A pod whose reported image is not one of this app's own gets no agent: no credentials, no
    /// uploads and no jobs. Stop and Remove go through RunPod and stay available.
    nonisolated static func refusesPodImage(_ image: String?) -> Bool {
        guard let image, !image.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        return !StudioSession.isVettedPodImage(image)
    }

    var podImageRefused: Bool {
        !demoMode && Self.refusesPodImage(verifiedPodImage ?? pod?.image)
    }

    nonisolated static let refusedPodImageMessage = "This cloud GPU runs a pod image ConceptStudio did not "
        + "build, so the app sends it no credentials or work. Stop it or remove it here."

    /// Drops the agent and revokes work already holding it: operations captured the agent before
    /// awaiting, so clearing `agent` alone would let their uploads and credentials still go out.
    /// The revision bump makes every outstanding agent reply fail its start-revision check.
    func refusePodImage() {
        message = Self.refusedPodImageMessage
        guard agent != nil else { return }
        agent = nil
        agentStartRevision += 1
        agentReadyAt = nil
        for task in [operationTask, reportTask, retrievalTask, watchdogSyncTask, checkpointHubRefreshTask] {
            task?.cancel()
        }
        watchdogSyncTask = nil
    }

    var verifiedPodOnCurrentAccount: Bool {
        verifiedPodKeyFingerprint == runpodKeyFingerprint && !runpodKeyFingerprint.isEmpty
            && StudioSession.isVettedPodImage(verifiedPodImage)
    }

    var podTrustsRunPodKey: Bool {
        !demoMode && hasRunningPod && !podCloudConflict && verifiedPodCloud == .secure && verifiedPodOnCurrentAccount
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
        guard !demoMode, agentSupportsScopedBudgets, podCanSelfStop, podWatchdogPolicyMatches,
              let status = watchdogStatus,
              let rate = status.hourlyRateUSD, rate > 0,
              !status.outputsUnsettled || status.keepRunningWhenIdle || status.renewOutputHold else { return false }
        switch status.stopCredentialSource {
        case "pod_env":
            return verifiedPodOnCurrentAccount
        case "client":
            return podTrustsRunPodKey && acknowledgedWatchdogKeyFingerprint == runpodKeyFingerprint
        default:
            return false
        }
    }

    var watchdogProtection: PodWatchdogProtection {
        if demoMode { return .demoSimulated }
        guard hasRunningPod else { return .connecting }
        if podWatchdogProtectsOffline { return .cloudProtected }
        if podImageRefused { return .unverifiedImageMacEnforced }
        guard agentReadyAt != nil, agentHealthCheckedRevision == agentStartRevision else { return .connecting }
        guard agentSupportsWatchdog, agentSupportsScopedBudgets else { return .olderImageMacEnforced }
        if !podUsesPodEnvKey, !podTrustsRunPodKey {
            if podCloud == .community || verifiedPodCloud == .community { return .communityCloudMacEnforced }
            if verifiedPodCloud == .secure, !StudioSession.isVettedPodImage(verifiedPodImage) {
                return .unverifiedImageMacEnforced
            }
            return .unknownCloudMacEnforced
        }
        if podWatchdogArmed, podCanSelfStop, !podWatchdogProtectsOffline { return .policySyncPending }
        if watchdogSyncError != nil { return .armingFailed }
        return .connecting
    }

    var trainingBudgetProtectionNote: String {
        if demoMode { return PodWatchdogProtection.demoSimulated.summary }
        guard hasRunningPod else {
            return "On Secure Cloud, running one of ConceptStudio's own images, the rented computer can "
                + "also stop itself. On Community Cloud or older images, keep this Mac awake with ConceptStudio "
                + "open and online."
        }
        return watchdogProtection.summary
    }

    private var runStopAtPodSpend: Double? {
        guard let run = activeBudgetedRun, let cap = run.gpuBudgetUSD, cap.isFinite, cap > 0 else { return nil }
        return max(0.0001, run.podSpendAtStart + max(0, cap - run.previousGPUCostUSD))
    }

    var activeComputeServiceJob: ComputeJob? {
        guard let pod else { return nil }
        return computeJobs?.records.first { job in
            guard job.podID == pod.id else { return false }
            if hasProductionReceipt {
                if job.state == .waiting { return job.baseline != nil }
                // Once the trainer has its run record, its original budget (including an explicit raise) governs.
                if job.kind == .training {
                    return job.state == .preparing && activeBudgetedRun?.runID != job.remoteID
                }
                return job.state.occupiesGPU
            }
            return (job.kind == .referenceBuild || job.kind == .upscale) && job.state.occupiesGPU
        }
    }

    var desiredWatchdogPolicy: PodWatchdogPolicy? {
        guard let pod, hasRunningPod, let saved, saved.budget.isFinite, saved.budget > 0 else { return nil }
        let hourlyRate = saved.hourlyRate.isFinite && saved.hourlyRate >= 0 ? saved.hourlyRate : 0
        let normalizedIdle = Self.normalizedIdleMinutes(idleMinutes)
        let previousObservation = (saved.lastObservedGPUCostUSD ?? 0)
            - hourlyRate * Double(Self.monitorIntervalSeconds) / 3600
        let serviceJob = activeComputeServiceJob
        let rendererOwnsClaim = isProductionLease && serviceInventory?.contains {
            $0.name == "comfy" && $0.active && $0.runID == watchdogStatus?.runBudgetID
        } == true
        let runCeiling = serviceJob?
            .ceiling ?? runStopAtPodSpend ?? (rendererOwnsClaim ? watchdogStatus?.runStopAtUSD : nil)
        let serviceID = serviceJob.flatMap { $0.kind == .render ? $0.id.uuidString : $0.remoteID }
        let managedRunID = serviceID ?? (rendererOwnsClaim ? watchdogStatus?.runBudgetID : nil) ??
            (runCeiling == nil ? saved.managedWatchdogRunID : activeBudgetedRun?.runID)
        return PodWatchdogPolicy(
            rentalBudgetUSD: saved.budget,
            runStopAtUSD: runCeiling ?? (managedRunID == nil ? saved.adoptedRunStopAtUSD : nil),
            runBudgetID: managedRunID,
            preservesRunCeiling: managedRunID == nil,
            minimumSpentUSD: max(saved.accruedGPUCostUSD, previousObservation),
            hourlyRateUSD: hourlyRate,
            idleMinutes: normalizedIdle,
            keepRunningWhenIdle: keepsRunningWhenIdle,
            outputsUnsettled: hasPendingOutputsCustody,
            renewOutputHold: hasPendingOutputsCustody && agentSupportsRenewableOutputHold,
            podID: pod.id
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
        guard status.id == pod?.id, !keyFingerprint.isEmpty, keyFingerprint == runpodKeyFingerprint else { return }
        verifiedPodKeyFingerprint = keyFingerprint
        verifiedPodCloud = status.resolvedCloud
        verifiedPodImage = status.image
        if !demoMode, Self.refusesPodImage(status.image) { refusePodImage() }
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

    func notePodStoppedExternally(wasSelfStopArmed: Bool, costUncertain: Bool, stopTimePassed: Bool) {
        confirmWatchdogStoppedIfTriggered()
        if let trigger = lastWatchdogTrigger {
            message = trigger.summary
        } else if stopTimePassed {
            message = "RunPod stopped this cloud GPU at its stop time. " + stoppedFilesSentence
        } else if wasSelfStopArmed {
            message = "This cloud GPU stopped while ConceptStudio was away. Its watchdog was armed at the last "
                + "check. " + stoppedFilesSentence
        } else {
            message = "RunPod reports that this cloud GPU stopped. " + stoppedFilesSentence
        }
        if costUncertain, let explanation = offlineSpendExplanation { message += " " + explanation }
        trainingState = "stopped"
    }

    nonisolated static func watchdogStatusMatchesAuthorizedPolicy(
        _ status: PodWatchdogStatus, policy: PodWatchdogPolicy
    ) -> Bool {
        status.armed && status.state == "armed" && status.podID == policy.podID
            && status.budgetUSD == policy.budgetUSD && status.hourlyRateUSD == policy.hourlyRateUSD
            && status.rentalBudgetUSD == policy.rentalBudgetUSD && policy.matchesRunReceipt(status)
            && status.estimatedSpentUSD.isFinite && status.estimatedSpentUSD >= policy.minimumSpentUSD
            && status.idleMinutes == policy.idleMinutes && status.keepRunningWhenIdle == policy.keepRunningWhenIdle
            && status.outputsUnsettled == policy.outputsUnsettled && status.renewOutputHold == policy.renewOutputHold
    }

    private func isCurrentWatchdogReply(for startRevision: Int, keyFingerprint: String) -> Bool {
        !Task.isCancelled && hasRunningPod && startRevision == agentStartRevision
            && keyFingerprint == runpodKeyFingerprint
    }

    private func readWatchdogCapabilities(_ agent: any PodAgent, for revision: Int, keyFingerprint: String) async {
        guard agentHealthCheckedRevision != revision, let health = try? await agent.health(),
              isCurrentWatchdogReply(for: revision, keyFingerprint: keyFingerprint) else { return }
        agentSupportsWatchdog = health.watchdog
        agentHasPodEnvKey = health.watchdogPodKey
        agentSupportsRenewableOutputHold = health.renewableOutputHold
        agentSupportsScopedBudgets = health.scopedBudgets
        agentHealthCheckedRevision = revision
        if !health.watchdog {
            watchdogStatus = nil
            watchdogSyncError = nil
            watchdogStateSettledRevision = revision
            saved?.podWatchdogSelfStopArmed = false
        }
    }

    private func probeAndSyncWatchdog(for startRevision: Int, change: WatchdogBudgetChange) async {
        guard hasRunningPod, startRevision == agentStartRevision, let agent else { return }
        let requestingKey = runpodKeyFingerprint
        await readWatchdogCapabilities(agent, for: startRevision, keyFingerprint: requestingKey)
        guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey),
              agentReadyAt != nil, agentSupportsWatchdog else { return }
        if change == .unchanged || !agentSupportsScopedBudgets {
            do {
                let current = try await agent.watchdogStatus()
                guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) else { return }
                if current.state == "disarmed" || current.podID == pod?.id {
                    reconcileAdoptedWatchdog(current)
                    applyWatchdogStatus(current, startRevision: startRevision)
                    if current.state == "stopping" || (current.state == "triggered" && current.stopConfirmed) {
                        return
                    }
                    if current.state == "triggered", !shouldRearmDeclinedTrigger(current) {
                        await enforcePodWatchdogTriggerIfNeeded(current)
                        return
                    }
                    if current.armed { try? await enforceLimits() }
                } else {
                    watchdogStatus = current
                    saved?.podWatchdogSelfStopArmed = false
                }
            } catch {
                guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) else { return }
                watchdogSyncError = error.localizedDescription
                return
            }
        }
        guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey),
              agentSupportsScopedBudgets, var policy = desiredWatchdogPolicy else { return }
        var allowRentalIncrease = false
        if case let .rentalRaised(amount) = change {
            policy.rentalBudgetUSD = amount
            allowRentalIncrease = true
        }
        var claim: WatchdogRunClaim?
        if case let .runAdmitted(admission) = change, admission.runID == policy.runBudgetID,
           policy.runStopAtUSD != nil {
            claim = admission
        }
        let sendKey = needsRunPodKeyTransmission()
        let resetIdle = watchdogNeedsIdleReset || appWorkInFlight > 0 || isBusy
            || (watchdogStatus?.state == "triggered" && watchdogStatus?.triggeredReason == "idle_timeout_reached")
        let needsSync = change != .unchanged || !podWatchdogPolicyMatches || sendKey || policy
            .renewOutputHold || resetIdle
        guard needsSync else { return }
        await pushWatchdogPolicy(
            policy,
            for: startRevision,
            sendKey: sendKey,
            resetIdle: resetIdle,
            allowRentalIncrease: allowRentalIncrease, claim: claim
        )
    }

    func syncWatchdogNow() async {
        await scheduleWatchdogSync()?.value
    }

    @discardableResult
    func scheduleWatchdogSync(_ change: WatchdogBudgetChange = .unchanged) -> Task<Void, Never>? {
        guard hasRunningPod, agent != nil else { return nil }
        let previous = watchdogSyncTask
        let revision = agentStartRevision
        let key = runpodKeyFingerprint
        let task = Task { [weak self] in
            await previous?.value
            guard let self, isCurrentWatchdogReply(for: revision, keyFingerprint: key) else { return }
            await probeAndSyncWatchdog(for: revision, change: change)
        }
        watchdogSyncTask = task
        return task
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
            let remoteRental = agentSupportsScopedBudgets ? status.rentalBudgetUSD : status.budgetUSD
            if let remoteBudget = remoteRental, remoteBudget.isFinite, remoteBudget > 0 {
                saved.budget = min(saved.budget, remoteBudget)
                budget = saved.budget
            }
            if status.estimatedSpentUSD.isFinite, status.estimatedSpentUSD > estimatedPodCost {
                saved.accruedGPUCostUSD = status.estimatedSpentUSD
                saved.lastObservedGPUCostUSD = max(saved.lastObservedGPUCostUSD ?? 0, status.estimatedSpentUSD)
                saved.started = billingDate()
                saved.lastObservedRunningAt = saved.started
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
        _ policy: PodWatchdogPolicy, for startRevision: Int, sendKey: Bool, resetIdle: Bool, allowRentalIncrease: Bool,
        claim: WatchdogRunClaim?
    ) async {
        guard startRevision == agentStartRevision, hasRunningPod, let agent else { return }
        let requestingKey = runpodKeyFingerprint
        let apiKey = sendKey ? runpodAPIKeyForWatchdog : nil
        let foreignRun = claim == nil && policy.runStopAtUSD != nil && watchdogStatus?.runStopAtUSD != nil
            && watchdogStatus?.runBudgetID != policy.runBudgetID
        let preserve = policy.preservesRunCeiling || foreignRun
        let request = PodWatchdogRequest(
            enabled: true,
            budgetUSD: policy.rentalBudgetUSD,
            runStopAtUSD: policy.runStopAtUSD,
            runBudgetID: preserve ? nil : policy.runBudgetID,
            runClaim: claim,
            preservesRunCeiling: preserve,
            allowRentalBudgetIncrease: allowRentalIncrease,
            spentBeforeArmUSD: max(policy.minimumSpentUSD, estimatedPodCost),
            hourlyRateUSD: policy.hourlyRateUSD,
            idleMinutes: policy.idleMinutes,
            keepRunningWhenIdle: policy.keepRunningWhenIdle,
            outputsUnsettled: policy.outputsUnsettled,
            renewOutputHold: policy.renewOutputHold ? true : nil,
            podID: policy.podID,
            runpodAPIKey: apiKey,
            resetIdle: resetIdle
        )
        do {
            let updated = try await agent.configureWatchdog(request)
            guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) else { return }
            guard updated.podID == policy.podID else { throw PodWatchdogPodIDMismatchError() }
            let acceptedRun = preserve || policy.matchesRunReceipt(updated)
            if apiKey != nil, acceptedRun, updated.canSelfStopPod, updated.stopCredentialSource == "client" {
                acknowledgedWatchdogKeyFingerprint = requestingKey
            }
            applyWatchdogStatus(
                updated,
                startRevision: startRevision,
                authorizedRentalRaise: allowRentalIncrease && acceptedRun ? policy.rentalBudgetUSD : nil,
                acknowledgedRun: acceptedRun && !preserve && policy.runStopAtUSD != nil ? policy.runBudgetID : nil
            )
            if resetIdle { watchdogNeedsIdleReset = false }
            watchdogSyncError = nil
            if updated.state == "triggered", !updated.stopConfirmed {
                await enforcePodWatchdogTriggerIfNeeded(updated)
            } else if updated.armed {
                try? await enforceLimits()
            }
        } catch is PodWatchdogStoppingError {
            if let current = try? await agent.watchdogStatus(), current.podID == policy.podID,
               isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) {
                applyWatchdogStatus(current, startRevision: startRevision)
            }
        } catch is PodWatchdogPodIDMismatchError {
            guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) else { return }
            watchdogStatus = nil
            acknowledgedWatchdogKeyFingerprint = nil
            watchdogSyncError = "Cloud GPU pod identity mismatch; RunPod API key was not accepted."
        } catch {
            guard isCurrentWatchdogReply(for: startRevision, keyFingerprint: requestingKey) else { return }
            watchdogSyncError = error.localizedDescription
        }
    }

    private func applyWatchdogStatus(
        _ status: PodWatchdogStatus, startRevision: Int, authorizedRentalRaise: Double? = nil,
        acknowledgedRun: String? = nil
    ) {
        watchdogStatus = status
        watchdogStateSettledRevision = startRevision
        observeRunCeiling(status, acknowledgedRun: acknowledgedRun)
        let reportedRental = agentSupportsScopedBudgets ? status.rentalBudgetUSD : status.budgetUSD
        if status.podID == pod?.id, let ceiling = reportedRental, ceiling.isFinite, ceiling > 0,
           let current = saved?.budget, ceiling < current || (ceiling == authorizedRentalRaise && ceiling != current) {
            saved?.budget = ceiling
            budget = ceiling
            persist()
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

    private func observeRunCeiling(_ status: PodWatchdogStatus, acknowledgedRun: String?) {
        guard agentSupportsScopedBudgets, var saved, status.podID == saved.pod.id || status.state == "disarmed"
        else { return }
        var managed = acknowledgedRun ?? saved.managedWatchdogRunID
        if managed != status.runBudgetID || status.runStopAtUSD == nil { managed = nil }
        let inherited = managed == nil ? status.runStopAtUSD : nil
        guard saved.managedWatchdogRunID != managed || saved.adoptedRunStopAtUSD != inherited else { return }
        saved.managedWatchdogRunID = managed
        saved.adoptedRunStopAtUSD = inherited
        self.saved = saved
        persist()
    }

    private func enforcePodWatchdogTriggerIfNeeded(_ status: PodWatchdogStatus) async {
        guard hasRunningPod, status.state == "triggered", !status.stopConfirmed,
              let reason = status.triggeredReason else { return }
        let stopForBudget = reason == "budget_cap_reached"
        let stopForIdle = reason == "idle_timeout_reached" && !keepsRunningWhenIdle
            && !isBusy && appWorkInFlight == 0 && !hasPendingOutputsCustody
        guard stopForBudget || stopForIdle else { return }
        await stopEverything(discardingPendingResult: stopForBudget, reason: stopForBudget ? .budget : .idle)
        if !hasRunningPod {
            confirmWatchdogStoppedIfTriggered()
            if let trigger = lastWatchdogTrigger { message = trigger.summary }
        }
    }
}
