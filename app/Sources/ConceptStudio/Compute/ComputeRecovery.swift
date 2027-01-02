import Foundation

extension ComputeService {
    /// What became of the GPU an AI app's training run rents. The running workspace knows more than the saved record.
    func agentRental(_ job: UUID) -> AgentRental {
        let live = ([gpu.saved].compactMap(\.self) + gpu.keptPods).first { $0.agentJob == job }
        guard let found = live ?? store.records.agentRentals[job] ?? nil else {
            return store.records.agentRentals[job] == nil ? .never : .mayBill
        }
        let bills = found.pod.mayBeBilling || found.stopAwaitingReadback == true
        return bills ? .mayBill : .stopped(cost: found.agentCost)
    }

    /// Preserve every separately billing ID during upgrade, including a create whose HTTP reply was lost.
    func recover(_ owned: [RentedPod], account: String) throws -> [RentedPod] {
        if !isStarting, let pending = store.records.pending, pending.account == account {
            let matches = owned.filter { $0.name == pending.name }
            guard matches.count <= 1 else { throw StudioError.message("Multiple pods match the pending rental.") }
            if let current = matches.first, gpu.pod == nil || gpu.pod?.id == current.id {
                if let token = try gpu.readAgentToken("pending." + pending.name) {
                    try gpu.saveAgentToken(token, "pod." + current.id)
                }
                let tracked = store.records.training.flatMap { $0.pod.id == current.id ? $0 : nil }
                var saved = tracked ?? SavedPod(
                    pod: current, started: pending.started, accruedGPUCostUSD: store.records.replacementSpendFloor ?? 0,
                    approvedHourlyRate: pending.rate, hourlyRate: max(pending.rate, current.cost),
                    budget: pending.cap, templateID: pending.templateID, trainer: pending.trainer,
                    rentsCaptionServer: pending.rentsCaptionServer, runID: "", runpodKey: account,
                    idleMinutes: pending.idleMinutes, keepsRunningWhenIdle: pending.keepsRunningWhenIdle,
                    volumeID: pending.volumeID ?? "pod:" + current.id,
                    agentSecret: pending.agentSecret, hubTokenOnPod: pending.hubTokenOnPod,
                    cloud: current.resolvedCloud,
                    adoptedPendingWatchdogReconcile: true
                )
                saved.agentJob = tracked?.agentJob ?? pending.agentJob
                if tracked == nil { saved.temporaryStorage = pending.volumeID == nil && current.keepsNoFiles != false }
                try store.update { $0.training = saved; $0.pending = nil; $0.replacementSpendFloor = nil }
                gpu.saved = saved
                gpu.pod = current
                if tracked == nil { gpu.recordRentalStart(current) }
                gpu.budget = pending.cap
                gpu.trainer = pending.trainer
                gpu.rentsCaptionServer = pending.rentsCaptionServer
                gpu.idleMinutes = pending.idleMinutes
                gpu.keepsRunningWhenIdle = pending.keepsRunningWhenIdle
                gpu.restoreAgentToken(podID: current.id)
                gpu.connectAgent(current)
                if current.isRunning { gpu.watch() }
                try? gpu.deleteAgentToken("pending." + pending.name)
            }
        }
        let render = owned.filter { $0.name?.hasPrefix(CockpitPodRental.namePrefix) == true }
        if rental.receipt == nil, let first = render.first(where: \.isRunning) ?? render.first {
            try rental.adopt(first, account: account)
        }
        if rental.receipt != nil { rental.startMonitoring() }
        return owned.filter { pod in
            pod.id != rental.receipt?.id || rental.receipt?.account != account
        }
    }

    func rememberDiscovered(_ observed: [RentedPod], account: String) throws {
        let tracked = Set(([gpu.saved].compactMap(\.self) + gpu.keptPods)
            .filter { $0.runpodKey == account }.map(\.pod.id) +
            [rental.receipt].compactMap { $0?.account == account ? $0?.id : nil })
        try store.update { records in
            var leases = records.discovered.filter { $0.account != account || !tracked.contains($0.pod.id) }
            for pod in observed where !tracked.contains(pod.id) {
                leases.removeAll { $0.account == account && $0.pod.id == pod.id }
                leases.append(RecoveredLease(account: account, pod: pod))
            }
            records.discovered = leases
        }
    }

    var recoveryHourlyRate: Double? {
        guard hasRecoveryWork else { return nil }
        let total = gpu.strayPods.reduce(0) { $0 + $1.cost } + (gpu.hasRunningPod ? gpu.pod?.cost ?? 0 : 0)
            + (store.records.pending?.rate ?? 0)
        return total > 0 ? total : nil
    }

    func reconcile() async {
        guard !isStarting else { return }
        await gpu.reconcile()
        await rental.refresh(userInitiated: true)
        if let provider = gpu.provider as? RunPodProvider {
            do { try await reconcileMissingRecoveries(provider) } catch { problem = error.localizedDescription }
        }
        if let provider = gpu.provider, store.records.awaitingStop != nil {
            do {
                try await confirmOutstandingStop(provider, account: gpu.runpodKeyFingerprint); problem = nil
            } catch { problem = error.localizedDescription }
        }
        if let pending = store.records.pending { problem = "RunPod has not confirmed the create named " + pending.name }
    }

    private func reconcileMissingRecoveries(_ provider: RunPodProvider) async throws {
        let account = SavedPod.fingerprint(provider.key)
        let unlisted = store.records.discovered.filter { lease in
            lease.account == account && lease.pod.mayBeBilling && !gpu.strayPods.contains { $0.id == lease.pod.id }
        }
        guard !unlisted.isEmpty else { return }
        let listed = try await ownedPods(provider)
        for lease in unlisted where !listed.contains(where: { $0.id == lease.pod.id }) {
            let exact = try await provider.cockpitPod(id: lease.pod.id)
            guard gpu.runpodKeyFingerprint == account, !isStarting else { throw CancellationError() }
            if let exact {
                guard exact.id == lease.pod.id else { throw StudioError.message("RunPod returned another pod.") }
                try rememberDiscovered([exact], account: account)
                if exact.mayBeBilling { gpu.strayPods.append(exact) }
            } else {
                try store.update { $0.discovered.removeAll { $0.id == lease.id } }
            }
        }
        refreshAwake()
    }

    /// Only an explicit recovery, under the account that sent create, can clear a lost reply by name.
    func recoverPendingTraining() async {
        guard !isStarting, let pending = store.records.pending else { return }
        do {
            guard let provider = gpu.provider as? RunPodProvider,
                  gpu.runpodKeyFingerprint == pending.account else {
                throw StudioError.message("Restore the RunPod account that requested this GPU.")
            }
            let found = try await provider.cockpitPod(named: pending.name)
            guard !isStarting, store.records.pending?.name == pending.name,
                  gpu.runpodKeyFingerprint == pending.account else { return }
            if let found {
                _ = try recover([found], account: pending.account)
            } else {
                try store.update { $0.pending = nil }
                try? gpu.deleteAgentToken("pending." + pending.name)
                try? await provider.deleteSecret(name: pending.agentSecret)
            }
            refreshAwake()
            problem = nil
        } catch { problem = error.localizedDescription }
    }

    func stopRecoveryPods() async {
        if store.records.pending != nil { await gpu.reconcile() }
        for pod in gpu.strayPods {
            await gpu.stopStrayPod(id: pod.id)
        }
    }
}
