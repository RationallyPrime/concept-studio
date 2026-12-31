import ConceptCore
import Foundation

// MARK: - Cost guards and stopping

extension GPUWorkspace {
    func perform(
        operation: TelemetryOperation = .studioWork,
        _ action: @escaping @MainActor () async throws -> Void
    ) async {
        guard !isBusy, !isStopping else { return }
        operationRevision += 1
        isBusy = true
        if hasRunningPod, agentReadyAt != nil, agentSupportsWatchdog { scheduleWatchdogSync() }
        let work = Task {
            defer {
                self.isBusy = false
                self.noteActivity()
                if self.hasRunningPod, self.agentReadyAt != nil, self.agentSupportsWatchdog {
                    self.scheduleWatchdogSync()
                }
            }
            do {
                try await action()
            } catch is CancellationError {
                self.message = ""
            } catch {
                // A disappearing view cancels its refresh; URLSession reports URLError.cancelled.
                guard !Task.isCancelled else { self.message = ""; return }
                self.telemetry.record(.operationFailed(operation: operation, error: TelemetryErrorKind(error)))
                DevTrace.shared.failure(operation.rawValue, error)
                self.message = error.localizedDescription
                if !self.restartBlockedByHost { self.failure = self.message }
            }
        }
        operationTask = work
        await withTaskCancellationHandler {
            await work.value
        } onCancel: {
            work.cancel()
        }
    }

    static let monitorIntervalSeconds = 5

    func watch() {
        monitorTask?.cancel()
        monitorTask = Task { [weak self] in
            while !Task.isCancelled {
                await self?.refresh()
                guard self?.hasRunningPod == true else { return }
                do {
                    try await Task.sleep(for: .seconds(self?.demoMode == true ? 1 : Self.monitorIntervalSeconds))
                } catch { return }
            }
        }
    }

    func refresh() async {
        if let refreshTask { await refreshTask.value; return }
        // The task clears itself as it finishes: a caller that joined it and resumes first must not find
        // the finished task still recorded, or its next refresh returns without refreshing anything.
        let work = Task {
            await self.refreshState()
            self.refreshTask = nil
        }
        refreshTask = work
        await work.value
    }

    func refreshState() async {
        guard let provider, let current = pod, hasRunningPod else { return }
        let startRevision = agentStartRevision
        let requestingKey = runpodKeyFingerprint
        let resultBefore = result
        let settlementRevision = isBusy ? nil : operationRevision
        let wasSelfStopArmed = wasPodWatchdogSelfStopArmed
        let providerStatus: RentedPod
        do {
            providerStatus = try await provider.status(id: current.id)
            try requireCurrentAgentStart(startRevision)
            guard requestingKey == runpodKeyFingerprint, providerStatus.id == current.id else { return }
        } catch is CancellationError {
            return
        } catch {
            guard requestingKey == runpodKeyFingerprint else { return }
            try? await enforceLimits()
            showRefreshFailure(error, for: startRevision)
            if startRevision == agentStartRevision, hasRunningPod { await syncWatchdogNow() }
            await stopIfIdle(startRevision: startRevision)
            return
        }
        if await resumeStillUnconfirmed(providerStatus) { return }
        if !(compute != nil ? providerStatus.mayBeBilling : providerStatus.isRunning) {
            saved?.stopAwaitingReadback = nil
            let costUncertain = freezePodCost(stoppedRate: providerStatus.cost)
            let stopTimePassed = pod?.stopDate.map { $0 <= billingDate() } == true
            pod = providerStatus
            persist()
            notePodStoppedExternally(
                wasSelfStopArmed: wasSelfStopArmed, costUncertain: costUncertain, stopTimePassed: stopTimePassed
            )
            await refreshStoppedGPUCharges()
            clearRefreshFailure()
            return
        }
        recordVerifiedProviderPod(providerStatus, keyFingerprint: requestingKey)
        let observedCost = max(saved?.lastObservedGPUCostUSD ?? 0, estimatedPodCost)
        saved?.lastObservedRunningAt = billingDate()
        saved?.lastObservedGPUCostUSD = observedCost
        updateHourlyRate(providerStatus)
        pod = providerStatus
        persist()
        do {
            try await stopUnapprovedRate(providerStatus, provider: provider)
            try await enforceLimits()
            guard hasRunningPod else { clearRefreshFailure(); return }
            await keepStopTime(provider: provider)
            guard let agent else {
                if podImageRefused { throw StudioError.message(Self.refusedPodImageMessage) }
                throw StudioError.message("This cloud GPU is running, but no RunPod API key is saved to reach it. "
                    + "Add the key under RunPod in Settings.")
            }
            try await pollAgentState(
                agent: agent, startRevision: startRevision,
                settlementRevision: settlementRevision, resultBefore: resultBefore
            )
            startAutomaticReport()
            startCheckpointDelivery()
            clearRefreshFailure()
        } catch is CancellationError {
            return
        } catch {
            showRefreshFailure(error, for: startRevision)
        }
        if startRevision == agentStartRevision { await syncWatchdogNow() }
        await stopIfIdle(startRevision: startRevision)
    }

    private func resumeStillUnconfirmed(_ status: RentedPod) async -> Bool {
        guard saved?.resumeUnconfirmed == true else { return false }
        if status.isRunning {
            saved?.resumeUnconfirmed = nil
            recordRentalStart(status)
            return false
        }
        try? await enforceLimits()
        if hasRunningPod { message = "RunPod has not confirmed the resume. Stop this exact GPU to release it." }
        return true
    }

    private func pollAgentState(
        agent: any PodAgent, startRevision: Int, settlementRevision: Int?, resultBefore: TrainingResult?
    ) async throws {
        if plan == nil {
            let currentPlan = try await agent.plan()
            try noteAgentReady(for: startRevision)
            plan = currentPlan
            let currentStorage = try? await agent.storageUsage()
            try requireCurrentAgentStart(startRevision)
            storage = currentStorage
        }
        let services = try await agent.services()
        try noteAgentReady(for: startRevision)
        updateServiceState(services)
        if message.hasPrefix("Your cloud GPU is rented and its control agent is connecting.") {
            message = "Your cloud GPU is connected and ready. "
                + "Its cost is visible below; you can stop it at any time."
        }
        let active = services.contains { $0.hasGPUWork }
        if active { lastActivity = Date() }
        updateTrainingService(services)
        refreshCheckpointHubCredential(services, agent: agent, startRevision: startRevision)
        if !runID.isEmpty { try await updateProgress(agent, services: services) }
        if settlementRevision == operationRevision, !isBusy, result == resultBefore {
            try await settleResult(agent, services: services)
        }
        if settlementRevision == operationRevision, !isBusy {
            try await settleGeneration(agent, services: services)
        }
    }

    /// Nothing holds the GPU, so it stops once the idle limit has passed.
    var stopsWhenIdle: Bool {
        hasRunningPod && agentReadyAt != nil
            && (!isProductionLease ||
                (refreshFailureMessage == nil && serviceInventory?.contains(where: \.hasGPUWork) == false
                    && activeComputeServiceJob?.state.occupiesGPU != true))
            && !keepsRunningWhenIdle && !isBusy && appWorkInFlight == 0 && !hasPendingOutputsCustody
    }

    private func stopIfIdle(startRevision: Int) async {
        guard startRevision == agentStartRevision, stopsWhenIdle,
              Date().timeIntervalSince(lastActivity) >= Double(Self.normalizedIdleMinutes(idleMinutes) * 60)
        else { return }
        await stopEverything(reason: .idle)
        if !hasRunningPod { message = "Stopped the idle cloud GPU to avoid further GPU charges." }
    }

    func requireCurrentAgentStart(_ startRevision: Int) throws {
        try Task.checkCancellation()
        guard startRevision == agentStartRevision, hasRunningPod else { throw CancellationError() }
    }

    func noteAgentReady(for startRevision: Int) throws {
        try requireCurrentAgentStart(startRevision)
        if agentReadyAt == nil {
            let ready = Date()
            agentReadyAt = ready
            lastActivity = ready
            persist()
            scheduleWatchdogSync()
        }
    }

    func enforceLimits(now: Date? = nil) async throws {
        guard let saved, hasRunningPod else { return }
        elapsedCost = estimatedPodCost(at: now ?? billingDate())
        let exceededRun = saved.adoptedRunStopAtUSD.map { elapsedCost >= $0 } == true || activeBudgetedRun
            .flatMap { run in
                run.gpuBudgetUSD.map { currentRunCost(run, podCost: elapsedCost) >= $0 }
            } == true
        let exceededJob = activeComputeServiceJob?.ceiling.map { elapsedCost >= $0 } == true
        if elapsedCost >= saved.budget || exceededRun || exceededJob {
            let stranded = resultNeedsSaving || resultUnsettled
            await stopEverything(discardingPendingResult: true, reason: .budget)
            if !hasRunningPod {
                let reason = exceededJob ? "This job's budget was reached."
                    : "Your cloud GPU's spending limit was reached."
                message = (exceededRun ? "This training run's budget was reached."
                    : reason) + " The GPU is stopped."
                    + (stranded || usesTemporaryStorage ? " " + outputCustodyExplanation : "")
            }
        }
    }

    var activeBudget: Double? {
        hasRunningPod ? saved?.budget : nil
    }

    var estimatedSpendText: String {
        let amount = StudioMoney.format(elapsedCost)
        return unconfirmedSpendReserve > 0 ? "up to \(amount)" : amount
    }

    @discardableResult
    func raiseBudget(to newBudget: Double) -> Bool {
        guard var saved, hasRunningPod, newBudget.isFinite, newBudget > saved.budget else {
            message = "Enter a spending limit above the current one."
            return false
        }
        saved.budget = newBudget
        self.saved = saved
        budget = newBudget
        persist()
        scheduleWatchdogSync(.rentalRaised(to: newBudget))
        message = "Spending limit raised to \(StudioMoney.format(newBudget))."
        return true
    }

    func stopEverything(
        discardingPendingResult: Bool = false, reason: TelemetryEndReason = .user,
        forSample confirmed: SampleGrid.Source? = nil
    ) async {
        func stillSelected() -> Bool {
            guard let confirmed else { return true }
            guard confirmed == sampleStopTarget, !resultNeedsSaving else {
                message = "The active training run or its outputs changed. No stop was sent."
                return false
            }
            return true
        }
        guard !isStopping, stillSelected() else { return }
        if !discardingPendingResult, resultNeedsSaving {
            if let result, result.state == .pending, result.localFolder != nil, resultIsOnThisPod(result) {
                message = "Checkpoint uploads are still pending. Retry publishing, or stop anyway. "
                    + outputCustodyExplanation
            } else {
                message = "Your trained model or generated outputs are not saved yet. Retrieve them first, or stop "
                    + "anyway. " + outputCustodyExplanation
            }
            return
        }
        guard await (discardingPendingResult ? true : saveCheckpointsBeforeStop()), stillSelected() else { return }
        isStopping = true
        defer { isStopping = false }
        checkpointDeliveryTask?.cancel()
        operationTask?.cancel()
        await operationTask?.value
        guard stillSelected(), let provider, let pod else { return }
        let requestingKey = runpodKeyFingerprint
        do {
            if saved?.resumeUnconfirmed != true, let current = try? await provider.status(id: pod.id) {
                guard current.id == pod.id, self.pod?.id == pod.id,
                      requestingKey == runpodKeyFingerprint else { return }
                if !(compute != nil ? current.mayBeBilling : current.isRunning) {
                    saved?.stopAwaitingReadback = nil
                    freezePodCost(stoppedRate: current.cost)
                    confirmWatchdogStoppedIfTriggered()
                }
                self.pod = current
                persist()
                if !(compute != nil ? current.mayBeBilling : current.isRunning) {
                    message = "RunPod confirms this cloud GPU is stopped. " + stoppedFilesSentence
                    trainingState = "stopped"
                    await refreshStoppedGPUCharges()
                    return
                }
            }
            guard self.pod?.id == pod.id, requestingKey == runpodKeyFingerprint, stillSelected() else { return }
            saved?.stopAwaitingReadback = true
            persist()
            try await provider.stop(id: pod.id)
            for _ in 0 ..< 20 {
                let updated = try await provider.status(id: pod.id)
                guard updated.id == pod.id, self.pod?.id == pod.id,
                      requestingKey == runpodKeyFingerprint else { return }
                if !(compute != nil ? updated.mayBeBilling : updated.isRunning) {
                    saved?.stopAwaitingReadback = nil
                    saved?.resumeUnconfirmed = nil
                    freezePodCost(stoppedRate: updated.cost, reason: reason)
                    confirmWatchdogStoppedIfTriggered()
                }
                self.pod = updated
                persist()
                if !(compute != nil ? updated.mayBeBilling : updated.isRunning) {
                    message = "Cloud GPU stopped. GPU billing has ended. " + stoppedFilesSentence
                    trainingState = "stopped"
                    await refreshStoppedGPUCharges()
                    return
                }
                try await Task.sleep(for: .seconds(1))
            }
            message = "Stop was requested, but RunPod has not confirmed it. Keep this window open and retry Stop."
        } catch {
            telemetry.record(.operationFailed(operation: .rental, error: TelemetryErrorKind(error)))
            DevTrace.shared.failure("rental stop", error)
            message = "Could not confirm the cloud GPU is stopped. Retry Stop or stop it in your RunPod account."
        }
    }

    func connectAgent(_ pod: RentedPod) {
        historyRunID = nil
        if demoMode {
            agent = DemoPodAgent(count: pod.gpu.count)
        } else if Self.refusesPodImage(pod.image) || (pod.id == self.pod?.id && podImageRefused) {
            refusePodImage()
        } else if let provider {
            let startRevision = agentStartRevision
            agent = PodAgentClient(
                baseURL: provider.url(for: pod, port: PodPort.agent), token: agentToken,
                transport: transport, downloader: downloader, uploader: uploader,
                beforeRequest: { @MainActor [weak self] in
                    guard let self, !podImageRefused else { throw CancellationError() }
                    try requireCurrentAgentStart(startRevision)
                },
                onResponse: { @MainActor [weak self] in
                    guard let self else { throw CancellationError() }
                    try noteAgentReady(for: startRevision)
                }
            )
        }
    }

    func beginAppWork() {
        appWorkInFlight += 1
        noteActivity()
        scheduleWatchdogSync()
    }

    func endAppWork() {
        appWorkInFlight = max(0, appWorkInFlight - 1)
        noteActivity()
        scheduleWatchdogSync()
    }

    func showRefreshFailure(_ error: any Error, for startRevision: Int) {
        guard startRevision == agentStartRevision, !Task.isCancelled, !isBusy else { return }
        message = error.localizedDescription
        refreshFailureMessage = message
    }

    func clearRefreshFailure() {
        if let refreshFailureMessage, message == refreshFailureMessage { message = "" }
        refreshFailureMessage = nil
    }

    func forgetPod(_ pod: RentedPod) async {
        if hasRunningPod { settleErasedStorage() }
        let agentSecret = saved?.agentSecret ?? ""
        self.pod = nil
        message = "Cloud GPU removed."
        storage = nil
        plan = nil
        saved = nil
        agent = nil
        restartBlockedByHost = false
        if !demoMode {
            if let compute {
                try? compute.store.update { $0.training = nil }
            } else {
                preferences.removeObject(forKey: Self.activePodKey)
            }
            try? deleteAgentToken("pod.\(pod.id)")
        }
        if !agentSecret.isEmpty, let provider { try? await provider.deleteSecret(name: agentSecret) }
    }

    func terminate(discardingUndeliveredOutputs: Bool = false) async {
        guard let provider, let target = pod else { return }
        let requestingKey = runpodKeyFingerprint
        let lost = undeliveredPodOutputs
        let temporary = usesTemporaryStorage
        let sharedStorage = !currentVolumeID.hasPrefix("pod:")
        let approvedLoss = discardingUndeliveredOutputs ? Set(lost) : []
        if !demoMode, await (try? provider.exists(id: target.id)) == false {
            guard pod?.id == target.id, runpodKeyFingerprint == requestingKey else { return }
            if compute != nil || !undeliveredPodOutputs.isEmpty,
               saved?.runpodKey != requestingKey || requestingKey.isEmpty {
                message = "Switch to the RunPod account that owns this disk to retrieve or remove its unsaved outputs."
                failure = message
                return
            }
            await forgetPod(target)
            message = "RunPod has no cloud GPU \(target.id) under the current key, so this app no longer tracks it"
                + (lost.isEmpty ? "" : " (with " + lost.joined(separator: ", ") + ")")
                + ". If you changed RunPod accounts, it may still exist, and bill storage, in the other account."
            return
        }
        guard pod?.id == target.id, runpodKeyFingerprint == requestingKey else { return }
        guard Set(undeliveredPodOutputs).isSubset(of: approvedLoss) else {
            message = "This cloud GPU holds outputs that have not been published or saved. "
                + (temporary ? "Save them before removing it. " + temporaryStorageExplanation
                    : "Start this same cloud GPU and retrieve them before removing it. " +
                    stoppedPodDiskCostExplanation)
            failure = message
            return
        }
        await stopEverything(discardingPendingResult: discardingUndeliveredOutputs)
        guard !hasRunningPod, pod?.id == target.id, runpodKeyFingerprint == requestingKey else { return }
        await perform {
            guard self.pod?.id == target.id, self.runpodKeyFingerprint == requestingKey,
                  Set(self.undeliveredPodOutputs).isSubset(of: approvedLoss) else {
                throw StudioError.message("The cloud GPU or its unsaved outputs changed. Review the disk again.")
            }
            self.message = "Removing cloud GPU…"
            try await provider.terminate(id: target.id)
            guard self.pod?.id == target.id else { return }
            await self.forgetPod(target)
            self.message = temporary ? "Cloud GPU removed." : lost.isEmpty
                ? "Cloud GPU removed. Its disk was deleted; separate saved storage remains in RunPod."
                : sharedStorage
                ? "Cloud GPU removed without collecting " + lost.joined(separator: ", ")
                + ". Its disk was deleted; separate saved storage remains in RunPod."
                : "Cloud GPU removed. Its disk was deleted with "
                + lost.joined(separator: ", ") + "; separate saved storage remains in RunPod."
        }
    }
}

extension GPUWorkspace {
    private func updateProgress(_ agent: any PodAgent, services: [AgentService]) async throws {
        if historyRunID != runID {
            // TensorBoard is started by train(); after an agent restart it is down until started again.
            if serviceUnavailableReason("tensorboard") == nil,
               !services.contains(where: { $0.name == "tensorboard" && $0.active }) {
                try? await agent.start("tensorboard", gpus: [], params: ["logdir": .string("/workspace/runs")])
            }
            // Retried on every refresh until the full curve arrives.
            if let history = try? await agent.history(runID: runID), !history.isEmpty {
                merge(history)
                historyRunID = runID
            }
        }
        if let point = try await agent.latest(runID: runID) { merge([point]) }
        if let log = try? await agent.runLog(runID: runID) { logs = log }
        persist()
        saveProjectRecord()
    }

    private func merge(_ incoming: [TrainingPoint]) {
        var byStep = Dictionary(points.map { ($0.step, $0) }, uniquingKeysWith: { first, _ in first })
        for point in incoming {
            byStep[point.step] = point
        }
        points = byStep.values.sorted { $0.step < $1.step }
    }
}
