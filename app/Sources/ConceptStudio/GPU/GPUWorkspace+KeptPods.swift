import Foundation

extension GPUWorkspace {
    /// Park the stopped computer without destroying its disk, credentials or output custody.
    func keepStoppedPod() async {
        guard let pod, !pod.isRunning else { return }
        monitorTask?.cancel()
        refreshTask?.cancel()
        await refreshTask?.value
        persist()
        if usesTemporaryStorage, await removeEmptyPod(pod) { return }
        if let saved {
            let parked = keptPods.filter { $0.pod.id != pod.id || $0.runpodKey != saved.runpodKey } + [saved]
            if let compute {
                do { try compute.store.update { $0.training = nil; $0.disks = parked } } catch {
                    failure = error.localizedDescription
                    return
                }
            }
            keptPods = parked
            if compute == nil { persistKeptPods() }
        }
        self.pod = nil
        saved = nil
        agent = nil
        plan = nil
        storage = nil
        result = nil
        generation = nil
        runID = ""
        points = []
        restartBlockedByHost = false
        if compute == nil, !demoMode { preferences.removeObject(forKey: Self.activePodKey) }
    }

    /// A stopped temporary pod holds nothing, so renting another removes it instead of keeping it.
    private func removeEmptyPod(_ empty: RentedPod) async -> Bool {
        guard empty.status == "EXITED", let provider, demoMode || saved?.runpodKey == runpodKeyFingerprint,
              undeliveredPodOutputs.isEmpty, await (try? provider.terminate(id: empty.id)) != nil,
              pod?.id == empty.id else { return false }
        await forgetPod(empty)
        (result, generation, runID, points) = (nil, nil, "", [])
        return true
    }

    func forgetMissingKeptPods(_ provider: any GPUProvider) async throws -> [String] {
        let account = runpodKeyFingerprint
        var missing: [String] = []
        for kept in keptPods where canForgetMissingKeptPod(kept, provider: provider) {
            if try await !provider.exists(id: kept.pod.id) { missing.append(kept.pod.id) }
        }
        guard !missing.isEmpty else { return [] }
        guard account == runpodKeyFingerprint else { throw CancellationError() }
        keptPods = keptPods.filter { !(missing.contains($0.pod.id) && canForgetMissingKeptPod($0, provider: provider)) }
        persistKeptPods()
        return missing
    }

    private func canForgetMissingKeptPod(_ kept: SavedPod, provider: any GPUProvider) -> Bool {
        if compute != nil {
            guard let owning = provider as? RunPodProvider else { return false }
            return !kept.runpodKey.isEmpty && kept.runpodKey == SavedPod.fingerprint(owning.key)
        }
        guard !demoMode, !undeliveredKeptPodOutputs(id: kept.pod.id).isEmpty else { return true }
        guard let provider = provider as? RunPodProvider else { return false }
        return !kept.runpodKey.isEmpty && kept.runpodKey == SavedPod.fingerprint(provider.key)
    }

    func persistKeptPods() {
        if let compute {
            try? compute.store.update { $0.disks = keptPods }
        } else if !demoMode, let data = try? JSONEncoder().encode(keptPods) {
            preferences.set(data, forKey: Self.keptPodsKey)
        }
    }

    /// The view confirms switching first. Stop confirmation completes before another pod starts.
    func startKeptPod(id: String) async {
        if let compute {
            await compute.trainingStart(resumeID: id, parked: true)
        } else { await resumeParkedPod(id: id) }
    }

    func resumeParkedPod(id: String, approval: ComputeResumeApproval? = nil) async {
        guard !isBusy, !isStopping, let kept = keptPods.first(where: { $0.pod.id == id }) else { return }
        if hasRunningPod { await stopEverything(discardingPendingResult: !usesTemporaryStorage) }
        guard !hasRunningPod else { return }
        await keepStoppedPod()
        let remaining = keptPods.filter { $0.pod.id != id || $0.runpodKey != kept.runpodKey }
        if let compute {
            do { try compute.store.update { $0.training = kept; $0.disks = remaining } } catch {
                failure = error.localizedDescription
                return
            }
        }
        keptPods = remaining
        saved = kept
        pod = kept.pod
        runID = kept.runID
        points = kept.points
        result = kept.result
        generation = kept.generation
        storage = kept.storage
        trainer = kept.trainer
        rentsCaptionServer = kept.rentsCaptionServer
        idleMinutes = kept.idleMinutes
        keepsRunningWhenIdle = kept.keepsRunningWhenIdle
        budget = kept.budget
        restoreAgentToken(podID: id)
        connectAgent(kept.pod)
        persist()
        persistKeptPods()
        await resumeTrainingPod(forPodID: id, approval: approval)
    }

    func removeKeptPod(id: String, discardingUndeliveredOutputs: Bool = false) async {
        let confirmed = discardingUndeliveredOutputs ? Set(undeliveredKeptPodOutputs(id: id)) : []
        await perform {
            guard let kept = self.keptPods.first(where: { $0.pod.id == id }),
                  let provider = self.provider else { return }
            let fingerprint = self.runpodKeyFingerprint
            let exists = try await provider.exists(id: id)
            if exists {
                let status = try await provider.status(id: id)
                guard status.id == id, self.runpodKeyFingerprint == fingerprint, self.pod?.id != id,
                      self.keptPods.contains(where: { $0.pod.id == id }) else { throw CancellationError() }
                guard !status.isRunning else {
                    throw StudioError.message("This cloud GPU is running. Start managing it before removing it.")
                }
                guard Set(self.undeliveredKeptPodOutputs(id: id)).isSubset(of: confirmed) else {
                    throw StudioError.message("This kept cloud GPU has unsaved outputs. Retrieve them first, "
                        + "or confirm that its disk and unsaved outputs can be deleted.")
                }
                try await provider.terminate(id: id)
            } else if self.runpodKeyFingerprint != fingerprint || !self.canForgetMissingKeptPod(
                kept,
                provider: provider
            ) {
                throw StudioError.message("This RunPod account cannot confirm the recovered cloud GPU is gone. "
                    + "Switch to the account that rented it to manage its unsaved outputs.")
            }
            self.keptPods.removeAll { $0.pod.id == id }
            self.persistKeptPods()
            if !self.demoMode { try? self.deleteAgentToken("pod.\(id)") }
            if !kept.agentSecret.isEmpty { try? await provider.deleteSecret(name: kept.agentSecret) }
            self.message = exists
                ? "Kept cloud GPU removed. Its disk was deleted; separate saved storage remains."
                : "RunPod has no cloud GPU \(id) under the current key, so this app no longer tracks it. "
                + "If you changed RunPod accounts, it may still exist, and bill storage, in the other account."
        }
    }

    func keptContents(_ record: SavedPod) -> String {
        if record.temporaryStorage == true { return "No files: it used temporary storage" }
        var parts = ["Model cache and workspace files"]
        if let usage = record.storage, usage.workspaceScoped == true {
            parts.append(ByteCountFormatter.string(fromByteCount: usage.usedBytes, countStyle: .file))
        }
        if let result = record.result { parts.append("training run \(result.runID)") }
        if let generation = record.generation { parts.append("comparison \(generation.runID)") }
        if record.adoptedOutputsUnsettled { parts.append("recovered outputs awaiting collection") }
        return parts.joined(separator: " · ")
    }

    /// Published RunPod storage rates, checked 2026-10-22: https://www.runpod.io/pricing
    static func networkStorageMonthlyRate(_ volume: GPUVolume) -> Double? {
        switch volume.type {
        case "STANDARD": volume.size > 1000 ? 0.05 : 0.07
        case "HIGH_PERFORMANCE": 0.14
        default: nil
        }
    }

    func keptStorageCost(_ record: SavedPod) -> String {
        if record.temporaryStorage == true { return "No storage charge: temporary files end with the cloud GPU" }
        if !record.volumeID.hasPrefix("pod:") {
            guard let volume = record.networkVolume ?? volumes.first(where: { $0.id == record.volumeID }),
                  let rate = Self.networkStorageMonthlyRate(volume) else {
                return "Storage cost/day unavailable: refresh storage details in RunPod."
            }
            return "Shared storage: about \(StudioMoney.format(Double(volume.size) * rate / 30))/day "
                + "(\(volume.size) GB; billed once for this volume)"
        }
        let daily = Double(record.keptDiskGB) * Self.stoppedPodDiskUSDPerGBMonth / 30
        return "Storage: about \(StudioMoney.format(daily))/day (\(record.keptDiskGB) GB disk)"
    }
}
