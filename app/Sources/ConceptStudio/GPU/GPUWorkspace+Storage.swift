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
    /// A stopped pod disk still holds its outputs, but deletion would destroy them.
    var hasUndeliveredPodOutputs: Bool {
        !undeliveredPodOutputs.isEmpty
    }

    /// The training runs and comparisons on this computer's pod disk that are neither pushed nor saved.
    var undeliveredPodOutputs: [String] {
        guard currentVolumeID.hasPrefix("pod:") else { return [] }
        let pending: (TrainingResult) -> Bool = {
            $0.volumeID == self.currentVolumeID && [.training, .pending].contains($0.state)
        }
        let pendingComparison: (GeneratedComparison) -> Bool = {
            $0.volumeID == self.currentVolumeID && [.generating, .pending].contains($0.state)
        }
        let runs = ([result].compactMap(\.self).filter(pending).map(\.runID)
            + runHistory.filter { $0.localSavedFolder == nil && $0.result.map(pending) == true }.map(\.runID))
            .map { "training run \($0)" }
        let comparisons = ([generation].compactMap(\.self) + generations).filter(pendingComparison)
            .map { "comparison \($0.runID)" }
        var seen: Set<String> = []
        return (runs + comparisons).filter { seen.insert($0).inserted }
    }

    /// RunPod keeps billing a stopped pod's disk. Its API reports no storage price, so this is an
    /// estimate at RunPod's published stopped-pod volume rate of $0.20 per GB per month.
    nonisolated static let stoppedPodDiskUSDPerGBMonth = 0.20

    /// What keeping this stopped computer's pod disk costs, stated as an estimate.
    var stoppedPodDiskCostExplanation: String {
        let monthly = Double(RunPodProvider.podDiskGB) * Self.stoppedPodDiskUSDPerGBMonth
        return "While stopped, its \(RunPodProvider.podDiskGB) GB disk costs about "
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
            + (lost.isEmpty ? "." : ", including " + lost.joined(separator: ", ") + ", which were never saved.")
    }

    var outputCustodyExplanation: String {
        currentVolumeID.hasPrefix("pod:")
            ? "Your files stay on this cloud GPU's disk while stopped. Start this same cloud GPU to retrieve "
            + "them; removing it deletes that disk. Storage charges continue while stopped."
            : "Your files stay on saved storage. Rent a cloud GPU on the same storage to retrieve them."
    }

    @discardableResult
    func freezePodCost(stoppedStatus: RentedPod? = nil, now: Date = Date()) -> Bool {
        guard hasRunningPod, var saved else { return false }
        let observedCost = saved.lastObservedGPUCostUSD ?? saved.accruedGPUCostUSD
        var costUncertain = false
        let reconciled: Double
        if let stoppedAt = stoppedStatus?.stoppedAt, stoppedAt >= saved.started {
            let billed = max(0, min(now, stoppedAt).timeIntervalSince(saved.started)) / 3600 * saved.hourlyRate
            reconciled = max(observedCost, saved.accruedGPUCostUSD + billed)
        } else if let uptime = stoppedStatus?.uptimeSeconds, uptime.isFinite, uptime >= 0 {
            let billed = uptime / 3600 * saved.hourlyRate
            reconciled = max(observedCost, saved.accruedGPUCostUSD + billed)
        } else if let triggeredAt = lastWatchdogTrigger?.triggeredAt, triggeredAt >= saved.started {
            let billed = max(0, min(now, triggeredAt).timeIntervalSince(saved.started)) / 3600 * saved.hourlyRate
            reconciled = max(observedCost, saved.accruedGPUCostUSD + billed)
        } else if let stoppedStatus, !stoppedStatus.isRunning {
            let lastObserved = saved.lastObservedRunningAt ?? saved.started
            if now.timeIntervalSince(lastObserved) > 60 {
                let elapsed = max(0, lastObserved.timeIntervalSince(saved.started)) / 3600 * saved.hourlyRate
                reconciled = max(observedCost, saved.accruedGPUCostUSD + elapsed)
                costUncertain = true
            } else {
                reconciled = max(observedCost, estimatedPodCost(at: now))
            }
        } else {
            reconciled = max(observedCost, estimatedPodCost(at: now))
        }
        saved.accruedGPUCostUSD = reconciled
        saved.lastObservedGPUCostUSD = reconciled
        saved.started = now
        self.saved = saved
        elapsedCost = saved.accruedGPUCostUSD
        return costUncertain
    }

    func updateHourlyRate(_ pod: RentedPod) {
        guard pod.isRunning, pod.cost > 0 else { return }
        saved?.hourlyRate = pod.cost
    }

    func startStoppedComputer() async {
        await perform {
            guard let provider = self.provider, let pod = self.pod, !pod.isRunning,
                  var saved = self.saved else {
                throw StudioError.message("Choose the stopped cloud GPU before starting it.")
            }
            guard self.budget.isFinite, self.budget > saved.accruedGPUCostUSD else {
                throw StudioError.message("Set the cloud GPU's budget above its GPU cost so far before starting it.")
            }
            self.restartBlockedByHost = false
            do {
                try await provider.start(id: pod.id)
            } catch {
                guard Self.hostHasNoFreeGPU(error) else { throw error }
                self.restartBlockedByHost = true
                throw StudioError.message("This cloud GPU's host has no free GPU, so it cannot start now. "
                    + "Try again later, or rent another GPU and keep this one’s files.")
            }
            let started = Date()
            saved.started = started
            saved.lastObservedRunningAt = started
            saved.lastObservedGPUCostUSD = saved.accruedGPUCostUSD
            saved.budget = self.budget
            saved.podWatchdogSelfStopArmed = false
            saved.adoptedPendingWatchdogReconcile = false
            saved.adoptedOutputsUnsettled = false
            saved.lastWatchdogTrigger = nil
            self.saved = saved
            self.pod = RentedPod(
                id: pod.id,
                status: "STARTING",
                cost: saved.hourlyRate,
                gpu: pod.gpu,
                name: pod.name,
                mounts: pod.mounts,
                cloud: pod.cloud,
                image: pod.image
            )
            self.persist()
            self.watch()
            let current = try await provider.status(id: pod.id)
            self.recordVerifiedProviderPod(current, keyFingerprint: self.runpodKeyFingerprint)
            self.updateHourlyRate(current)
            self.pod = current
            self.connectAgent(current)
            self.lastActivity = Date()
            self.persist()
            self.watch()
            self.message = "Cloud GPU start requested. GPU billing resumes; its original workspace files are kept."
        }
    }
}
