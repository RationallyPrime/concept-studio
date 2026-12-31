import ConceptCore
import Foundation

extension GPUWorkspace {
    func refreshStorage() async {
        await perform {
            guard let agent = self.agent, self.hasRunningPod else {
                throw StudioError.message("Connect a cloud GPU to read its workspace storage usage.")
            }
            self.storage = try await agent.storageUsage()
        }
    }

    func cleanupDatasets() async {
        await perform {
            guard let agent = self.agent, self.hasRunningPod else {
                throw StudioError.message("Connect a cloud GPU to clean completed dataset copies on its storage.")
            }
            self.message = "Removing eligible completed dataset copies. Models and results are kept."
            try await self.requireServices(["cleanup-datasets"], from: agent)
            try await agent.start("cleanup-datasets", gpus: [], params: [:])
            try await self.waitForService("cleanup-datasets")
            self.storage = try await agent.storageUsage()
            self.message = "Dataset cleanup finished. Active inputs, the last three resumable datasets, "
                + "models and results are kept."
        }
    }
}

extension GPUWorkspace {
    var hasUndeliveredPodOutputs: Bool {
        !undeliveredPodOutputs.isEmpty
    }

    var undeliveredPodOutputs: [String] {
        guard let pod else { return [] }
        return undeliveredOutputs(
            podID: pod.id, on: currentVolumeID, result: result, generation: generation,
            recoveredCustody: saved?.adoptedOutputsUnsettled == true
        )
    }

    func undeliveredKeptPodOutputs(id: String) -> [String] {
        guard let kept = keptPods.first(where: { $0.pod.id == id }) else { return [] }
        let volume = kept.volumeID.isEmpty ? (kept.pod.volumeID ?? "pod:" + id) : kept.volumeID
        return undeliveredOutputs(
            podID: id, on: volume, result: kept.result ?? kept.run?.result, generation: kept.generation,
            recoveredCustody: kept.adoptedOutputsUnsettled
        )
    }

    private func undeliveredOutputs(
        podID: String, on volume: String, result: TrainingResult?,
        generation: GeneratedComparison?, recoveredCustody: Bool
    ) -> [String] {
        // Reference and upscale collection still needs the original pod even on shared storage.
        guard volume.hasPrefix("pod:") else {
            return computeJobs?.uncollectedOutputs(on: podID, kinds: [.referenceBuild, .upscale]) ?? []
        }
        let pending: (TrainingResult) -> Bool = {
            $0.volumeID == volume && [.training, .pending].contains($0.state)
        }
        let pendingComparison: (GeneratedComparison) -> Bool = {
            $0.volumeID == volume && [.generating, .pending].contains($0.state)
        }
        let pendingHistory = runHistory.filter { run in
            guard let result = run.result, pending(result) else { return false }
            return run.localSavedFolder == nil || (result.state == .pending && result.destination == .hub)
        }
        let runs = ([result].compactMap(\.self).filter(pending).map(\.runID) + pendingHistory.map(\.runID))
            .map { "training run \($0)" }
        let comparisons = ([generation].compactMap(\.self) + generations).filter(pendingComparison)
            .map { "comparison \($0.runID)" }
        var seen: Set<String> = []
        let recovered = recoveredCustody ? ["unsaved outputs reported by the recovered cloud GPU"] : []
        let jobs = computeJobs?.uncollectedOutputs(on: podID) ?? []
        return (runs + comparisons + recovered + jobs).filter { seen.insert($0).inserted }
    }

    /// RunPod keeps billing a stopped pod's disk. Its API reports no storage price, so this is an
    /// estimate at RunPod's published stopped-pod volume rate of $0.20 per GB per month.
    nonisolated static let stoppedPodDiskUSDPerGBMonth = 0.20

    /// What keeping this stopped computer's pod disk costs, stated as an estimate.
    var stoppedPodDiskCostExplanation: String {
        let size = saved?.keptDiskGB ?? RunPodProvider.podDiskGB
        let monthly = Double(size) * Self.stoppedPodDiskUSDPerGBMonth
        return "While stopped, its \(size) GB disk costs about "
            + "\(StudioMoney.format(monthly)) a month (estimated)."
    }

    /// RunPod's refusal to start a stopped pod whose host machine has no GPU free for it.
    nonisolated static func hostHasNoFreeGPU(_ error: any Error) -> Bool {
        let text = error.localizedDescription.lowercased()
        return ["not enough free gpu", "no free gpu", "no longer any instances available", "not enough gpus"]
            .contains { text.contains($0) }
    }

    /// What removing this computer to rent another would cost on its disk.
    var removalLossExplanation: String {
        guard currentVolumeID.hasPrefix("pod:") else {
            return "Its files are on saved storage, which stays; rent the new cloud GPU on that storage."
        }
        let lost = undeliveredPodOutputs
        return "Removing it deletes its disk: the uploaded dataset copies, downloaded models and checkpoints"
            + (lost.isEmpty ? "." : ", including pending outputs for " + lost.joined(separator: ", ") + ".")
    }

    var outputCustodyExplanation: String {
        if usesTemporaryStorage { return temporaryStorageExplanation }
        if currentVolumeID.hasPrefix("pod:") {
            return "Your files stay on this cloud GPU's disk while stopped. Start this same cloud GPU to retrieve "
                + "them; removing it deletes that disk. Storage charges continue while stopped."
        }
        if hasUndeliveredPodOutputs {
            return "Your files stay on saved storage. Start this same cloud GPU to collect its pending Compute jobs."
        }
        return "Your files stay on saved storage. Rent a cloud GPU on the same storage to retrieve them."
    }

    var unconfirmedSpendReserve: Double {
        saved?.unconfirmedSpendReserve ?? 0
    }

    var offlineSpendExplanation: String? {
        guard let saved, saved.unconfirmedSpendReserve > 0 else { return nil }
        let lower = max(0, saved.accruedGPUCostUSD - saved.unconfirmedSpendReserve)
        return "The final GPU charge while this Mac was offline is uncertain. Before this start, "
            + "estimated GPU spend was between \(StudioMoney.format(lower)) and "
            + "\(StudioMoney.format(saved.accruedGPUCostUSD)). The spending limit uses the upper estimate."
    }

    @discardableResult
    func freezePodCost(
        stoppedRate: Double? = nil, now suppliedDate: Date? = nil, reason: TelemetryEndReason? = nil
    ) -> Bool {
        let now = suppliedDate ?? billingDate()
        guard hasRunningPod, var saved else { return false }
        recordRentalEnd(saved, at: now, reason: reason)
        let lastRunning = min(now, max(saved.started, saved.lastObservedRunningAt ?? saved.started))
        let observed = max(saved.lastObservedGPUCostUSD ?? 0, estimatedPodCost(at: lastRunning))
        // RunPod ended it at its stop time, give or take its own delay, however late Studio found out.
        let ended = pod?.stopDate.map { max(lastRunning, min(now, $0.addingTimeInterval(120))) } ?? now
        let gap = max(0, ended.timeIntervalSince(lastRunning))
        let rate = max(saved.hourlyRate, stoppedRate ?? 0)
        let potential = gap / 3600 * rate
        if !demoMode, gap > 60, potential > 0 {
            saved.offlineGPUCharges = SavedPod.OfflineGPUCharges(
                lastRunningAt: lastRunning, firstStoppedAt: ended, costAtLastObservation: observed,
                previousReserve: saved.unconfirmedSpendReserve, hourlyRate: rate
            )
            saved.unconfirmedSpendReserve += potential
        }
        saved.accruedGPUCostUSD = observed + potential
        saved.lastObservedGPUCostUSD = saved.accruedGPUCostUSD
        if let stoppedRate, stoppedRate > 0 { saved.hourlyRate = stoppedRate }
        saved.started = now
        self.saved = saved
        elapsedCost = saved.accruedGPUCostUSD
        return saved.unconfirmedSpendReserve > 0
    }

    func refreshStoppedGPUCharges() async {
        guard !hasRunningPod, let id = pod?.id, let charges = saved?.offlineGPUCharges,
              let provider = provider as? RunPodProvider else { return }
        let fingerprint = runpodKeyFingerprint
        guard let posted = try? await provider.reportedOfflineGPUCharges(podID: id, interval: charges),
              posted.total.isFinite, !hasRunningPod, pod?.id == id, runpodKeyFingerprint == fingerprint,
              var saved, saved.offlineGPUCharges == charges else { return }
        let hours = charges.firstStoppedAt.timeIntervalSince(charges.lastRunningAt) / 3600
        let rate = max(charges.hourlyRate, posted.highestHourlyCharge)
        let upper = max(saved.accruedGPUCostUSD, charges.costAtLastObservation + hours * rate)
        let floor = max(
            saved.accruedGPUCostUSD - saved.unconfirmedSpendReserve,
            charges.costAtLastObservation - charges.previousReserve + posted.total
        )
        saved.accruedGPUCostUSD = max(upper, floor)
        saved.unconfirmedSpendReserve = saved.accruedGPUCostUSD - floor
        saved.lastObservedGPUCostUSD = saved.accruedGPUCostUSD
        self.saved = saved
        elapsedCost = saved.accruedGPUCostUSD
        persist()
    }

    func updateHourlyRate(_ pod: RentedPod) {
        guard pod.isRunning, pod.cost > 0 else { return }
        saved?.hourlyRate = pod.cost
    }

    private func restartLimit(
        for saved: SavedPod, additionalAllowance: Double?, confirmedPodID: String?
    ) throws -> Double {
        let cap: Double
        if let additionalAllowance {
            guard confirmedPodID == saved.pod.id, saved.unconfirmedSpendReserve > 0,
                  additionalAllowance.isFinite, additionalAllowance > 0 else {
                throw StudioError.message("Confirm a positive additional GPU allowance for this cloud GPU.")
            }
            cap = saved.accruedGPUCostUSD + additionalAllowance
        } else {
            cap = budget
        }
        guard cap.isFinite, cap > saved.accruedGPUCostUSD else {
            if let explanation = offlineSpendExplanation {
                throw StudioError.message(explanation + " To restart, choose a limit above the upper estimate "
                    + "or explicitly authorize an additional GPU allowance.")
            }
            throw StudioError.message("Set the cloud GPU's budget above its GPU cost so far before starting it.")
        }
        return cap
    }

    /// A temporary pod restarts empty, so a new rental is the same thing with a choice of GPU.
    nonisolated static let nothingToRestart = StudioError.message(
        "This cloud GPU used temporary storage and kept no files. Rent a new one."
    )

    func startStoppedComputer(additionalAllowance: Double? = nil, forPodID id: String? = nil) async {
        guard !usesTemporaryStorage || (id != nil && id != pod?.id) else {
            message = Self.nothingToRestart.localizedDescription
            return
        }
        if let compute, let target = id ?? pod?.id {
            await compute.trainingStart(resumeID: target, allowance: additionalAllowance)
        } else { await resumeTrainingPod(additionalAllowance: additionalAllowance, forPodID: id) }
    }

    private func requestResume(
        _ provider: any GPUProvider,
        pod: RentedPod,
        saved: SavedPod,
        started: Date,
        cap: Double
    ) async throws -> RentedPod? {
        var receipt: RentedPod?
        if let compute {
            var starting = saved
            starting.started = started
            starting.budget = cap
            starting.approvedHourlyRate = saved.hourlyRate
            starting.resumeUnconfirmed = true
            starting.pod = RentedPod(
                id: pod.id,
                status: "STARTING",
                cost: saved.hourlyRate,
                gpu: pod.gpu,
                name: pod.name,
                mounts: pod.mounts,
                cloud: pod.cloud,
                image: pod.image
            )
            try compute.store.update { $0.training = starting }
            self.saved = starting
            self.pod = starting.pod
        }
        do {
            receipt = try await provider.start(id: pod.id, stopAt: plannedStopTime(
                spendingLeft: cap - saved.accruedGPUCostUSD, hourlyRate: saved.hourlyRate
            ).date)
        } catch {
            if Self.hostHasNoFreeGPU(error) {
                if let compute {
                    try compute.store.update { $0.training = saved }
                    self.saved = saved
                    self.pod = pod
                }
                restartBlockedByHost = true
                throw StudioError.message("This cloud GPU's host has no free GPU, so it cannot start now. "
                    + "Try again later, or rent another GPU and keep this one’s files.")
            }
            guard compute != nil || error is URLError || error is CancellationError else { throw error }
        }
        if receipt == nil {
            let readback = try? await provider.status(id: pod.id)
            receipt = readback?.id == pod.id ? readback : nil
        }
        return compute != nil && receipt?.isRunning != true ? nil : receipt
    }

    func resumeTrainingPod(
        additionalAllowance: Double? = nil,
        forPodID id: String? = nil,
        approval: ComputeResumeApproval? = nil
    ) async {
        await perform(operation: .rental) {
            guard let provider = self.provider, let pod = self.pod, !pod.isRunning,
                  id == nil || id == pod.id else {
                throw StudioError.message("Choose the stopped cloud GPU before starting it.")
            }
            guard !self.usesTemporaryStorage else { throw Self.nothingToRestart }
            let fingerprint = self.runpodKeyFingerprint
            await self.refreshStoppedGPUCharges()
            guard var saved = self.saved, self.pod?.id == pod.id, !self.hasRunningPod,
                  self.runpodKeyFingerprint == fingerprint else { throw CancellationError() }
            if let floor = self.compute?.store.records.replacementSpendFloor {
                saved.accruedGPUCostUSD = max(floor, saved.accruedGPUCostUSD)
            }
            let cap = try self.restartLimit(for: saved, additionalAllowance: additionalAllowance, confirmedPodID: id)
            if let approval {
                guard cap == approval.cap, self.idleMinutes == approval.idle,
                      self.keepsRunningWhenIdle == approval.keepsRunning, fingerprint == approval.account else {
                    throw StudioError.message("Review the updated spend and idle limits before starting.")
                }
                saved.hourlyRate = approval.rate
            }
            self.restartBlockedByHost = false
            let started = self.billingDate()
            let receipt = try await self.requestResume(provider, pod: pod, saved: saved, started: started, cap: cap)
            guard self.pod?.id == pod.id, let latest = self.saved, latest.pod.id == pod.id else {
                throw StudioError.message("Check the start request for \(pod.id) in RunPod.")
            }
            saved = latest
            saved.accruedGPUCostUSD = max(
                saved.accruedGPUCostUSD,
                self.compute?.store.records.replacementSpendFloor ?? 0
            )
            if let receipt, !receipt.isRunning {
                self.pod = receipt
                self.persist()
                throw StudioError.message("RunPod still reports this cloud GPU as \(receipt.status).")
            }
            if receipt?.isRunning == true { saved.resumeUnconfirmed = nil }
            if !fingerprint.isEmpty { saved.runpodKey = fingerprint }
            saved.started = started
            saved.lastObservedRunningAt = started
            saved.lastObservedGPUCostUSD = saved.accruedGPUCostUSD
            saved.budget = cap
            self.budget = cap
            saved.podWatchdogSelfStopArmed = false
            saved.adoptedPendingWatchdogReconcile = false
            saved.adoptedRunStopAtUSD = nil
            saved.managedWatchdogRunID = nil
            saved.offlineGPUCharges = nil
            saved.lastWatchdogTrigger = nil
            self.saved = saved
            let current = receipt ?? RentedPod(
                id: pod.id,
                status: "STARTING",
                cost: saved.hourlyRate,
                gpu: pod.gpu,
                name: pod.name,
                mounts: pod.mounts,
                cloud: pod.cloud,
                image: pod.image
            )
            self.pod = current
            if let receipt {
                self.recordVerifiedProviderPod(receipt, keyFingerprint: fingerprint)
                self.updateHourlyRate(receipt)
                self.recordRentalStart(receipt)
            }
            self.connectAgent(current)
            self.lastActivity = Date()
            self.persist()
            if let compute = self.compute { try compute.store.update { $0.replacementSpendFloor = nil } }
            self.watch()
            if let receipt { try await self.stopUnapprovedRate(receipt, provider: provider) }
            self.failure = nil
            self.describeResume(fingerprint: fingerprint, confirmed: receipt != nil)
        }
    }

    private func describeResume(fingerprint: String, confirmed: Bool) {
        if runpodKeyFingerprint != fingerprint {
            message = "Start was requested under the previously selected account. "
                + "Switch back to that account to manage this cloud GPU."
        } else if !confirmed {
            message = "RunPod has not confirmed Start. ConceptStudio is checking whether this GPU is billing."
        } else {
            message = "Cloud GPU start requested. GPU billing resumes; its original workspace files are kept."
        }
    }
}
