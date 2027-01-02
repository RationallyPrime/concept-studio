import Foundation

extension GPUWorkspace {
    func rent() async {
        if let compute {
            await compute.trainingStart()
        } else { await createTrainingPod() }
    }

    func createTrainingPod() async {
        await perform(operation: .rental) {
            guard !self.hasRunningPod else {
                throw StudioError.message("Stop your running cloud GPU before renting another.")
            }
            guard let provider = self.provider,
                  let offer = self.availableOffers.first(where: { $0.id == self.selectedGPU }),
                  self.selectedVolume.isEmpty || self.volumes.contains(where: { $0.id == self.selectedVolume }),
                  self.budget.isFinite, self.budget > 0 else {
                throw StudioError.message("Choose an available cloud GPU and a positive budget.")
            }
            let volume = self.volumes.first { $0.id == self.selectedVolume }
            let rentingKey = self.runpodKeyFingerprint
            let rate = self.quotedHourlyRate
            let cap = self.budget
            let idle = self.idleMinutes
            let keepIdle = self.keepsRunningWhenIdle
            let captioning = self.rentsCaptionServer
            let trainer = self.trainer
            let count = self.gpuCount
            let template = try self.podTemplateID
            let started = self.billingDate()
            self.message = "Reserving your cloud GPU…"
            await self.keepStoppedPod()
            self.agentToken = try Self.newAgentToken()
            // Credentials go to the account's secret store; the pod only ever sees placeholders.
            let credentials = try await self.storeCredentials(provider, cloud: offer.cloud)
            guard self.runpodKeyFingerprint == rentingKey else {
                if !credentials.agentSecret.isEmpty { try? await provider.deleteSecret(name: credentials.agentSecret) }
                throw CancellationError()
            }
            self.message = "Creating your cloud GPU…"
            guard self.selectedGPU == offer.id, rate == self.quotedHourlyRate, self.budget == cap,
                  self.idleMinutes == idle, self.keepsRunningWhenIdle == keepIdle, count == self.gpuCount,
                  self.selectedVolume == (volume?.id ?? ""),
                  try self.podTemplateID == template else { throw StudioError.message("Review the changed GPU quote.") }
            let name = try self.reserveTrainingCreate(started: started, credentials: credentials, volume: volume)
            let created = try await self.createPod(
                provider,
                offer: offer,
                volume: volume,
                credentials: credentials,
                name: name
            )
            self.pod = created
            self.plan = nil
            self.storage = nil
            self.runID = ""
            self.trainingState = "Not started"
            self.points = []
            self.regularizationProgress = nil
            self.logs = ""
            self.elapsedCost = self.compute?.store.records.replacementSpendFloor ?? 0
            self.saved = SavedPod(
                pod: created, started: started,
                accruedGPUCostUSD: self.compute?.store.records.replacementSpendFloor ?? 0,
                lastObservedGPUCostUSD: self.compute?.store.records.replacementSpendFloor ?? 0,
                lastObservedRunningAt: started,
                approvedHourlyRate: rate, hourlyRate: max(created.cost, rate),
                budget: cap, trainer: trainer, rentsCaptionServer: captioning,
                runID: "", runpodKey: rentingKey,
                idleMinutes: Self.normalizedIdleMinutes(self.idleMinutes),
                keepsRunningWhenIdle: keepIdle,
                volumeID: volume?.id ?? "pod:" + created.id,
                agentSecret: credentials.agentSecret, hubTokenOnPod: credentials.holdsHubToken,
                cloud: offer.cloud
            )
            self.recordVerifiedProviderPod(created, keyFingerprint: rentingKey)
            self.saved?.templateID = template
            self.saved?.agentJob = self.agentJob
            self.saved?.networkVolume = volume
            self.saved?.temporaryStorage = volume == nil && created.keepsNoFiles != false
            self.erasedStorageNote = nil
            self.recordRentalStart(created)
            self.connectAgent(created)
            self.lastActivity = Date()
            self.watch()
            try await self.confirmTrainingCreate(created, name: name, provider: provider)
            self.message = "Your cloud GPU is rented and its control agent is connecting. "
                + "Its cost is visible below; you can stop it at any time."
        }
    }

    private func reserveTrainingCreate(
        started: Date,
        credentials: PodCredentials,
        volume: GPUVolume?
    ) throws -> String {
        let prefix = PodNaming.name(project: projectFolder?.lastPathComponent ?? "")
        guard let compute else { return prefix }
        let name = prefix + "-" + UUID().uuidString.lowercased()
        let pending = try PendingTrainingRental(
            account: runpodKeyFingerprint,
            name: name,
            started: started,
            rate: quotedHourlyRate,
            cap: budget,
            idleMinutes: idleMinutes,
            agentSecret: credentials.agentSecret, keepsRunningWhenIdle: keepsRunningWhenIdle,
            rentsCaptionServer: rentsCaptionServer, hubTokenOnPod: credentials.holdsHubToken,
            templateID: podTemplateID, trainer: trainer,
            volumeID: volume?.id,
            agentJob: agentJob
        )
        try saveAgentToken(agentToken, "pending." + name)
        try compute.store.update { $0.pending = pending }
        return name
    }

    private func confirmTrainingCreate(
        _ created: RentedPod,
        name: String,
        provider: any GPUProvider
    ) async throws {
        guard !demoMode else { return }
        persist()
        do {
            try saveAgentToken(agentToken, "pod." + created.id)
            if let compute {
                try compute.store.update { $0.pending = nil; $0.replacementSpendFloor = nil }
                try? deleteAgentToken("pending." + name)
            }
        } catch {
            try await provider.stop(id: created.id)
            throw error
        }
        if compute != nil { try await stopUnapprovedRate(created, provider: provider) }
    }
}

extension GPUWorkspace {
    /// The provider's eventual assignment can cost more than the catalog approval, including
    /// after a lost start reply. Keep that approval through polling and recovery until EXITED.
    func stopUnapprovedRate(_ current: RentedPod, provider: any GPUProvider) async throws {
        guard compute != nil, current.isRunning, current.id == pod?.id,
              let approved = saved?.approvedHourlyRate, current.cost > approved else { return }
        let account = runpodKeyFingerprint
        guard account == saved?.runpodKey else { throw StudioError.message("Restore the rental’s RunPod account.") }
        saved?.stopAwaitingReadback = true
        persist()
        try await provider.stop(id: current.id)
        let stopped = try await provider.status(id: current.id)
        guard stopped.id == current.id, stopped.status == "EXITED", account == runpodKeyFingerprint,
              stopped.id == pod?.id
        else { throw StudioError.message("The GPU exceeded its quote. Stop is unconfirmed.") }
        freezePodCost(stoppedRate: current.cost, reason: .error)
        saved?.stopAwaitingReadback = false
        pod = stopped
        persist()
        throw StudioError.message("RunPod assigned a higher hourly rate than approved. The GPU was stopped.")
    }
}
