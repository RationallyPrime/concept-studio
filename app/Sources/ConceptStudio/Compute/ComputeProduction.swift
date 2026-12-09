import Foundation

extension GPUWorkspace {
    var hasProductionReceipt: Bool {
        guard let accepted = productionTemplate, accepted.hasPinnedImage, let saved else { return false }
        return saved.templateID == accepted.templateID && saved.pod.id == pod?.id
    }

    func observedProductionSpend(for job: ComputeJob?) -> Double? {
        guard let job, let id = job.podID, let start = job.startedAt, let segment = saved?.started,
              start >= segment else { return nil }
        return observedProductionSpend(on: id)
    }

    func observedProductionSpend(on id: String) -> Double? {
        guard isProductionLease, pod?.id == id, hasRunningPod, saved?.unconfirmedSpendReserve == 0 else { return nil }
        return estimatedPodCost
    }

    var isProductionLease: Bool {
        hasProductionReceipt && verifiedPodImage == productionTemplate?.image && verifiedPodOnCurrentAccount
    }
}

extension ComputeService {
    var combinedRenderPod: SavedPod? {
        guard gpu.isProductionLease, let saved = gpu.saved, gpu.hasRunningPod,
              saved.pod.gpu.id == gpu.productionTemplate?.gpuID, saved.pod.gpu.count == 1,
              gpu.podTrustsRunPodKey, !gpu.isStopping, gpu.agent != nil,
              Self.hasProductionServices(gpu.serviceInventory ?? []) else { return nil }
        return saved
    }

    static func hasProductionServices(_ services: [AgentService]) -> Bool {
        let installed = services.filter { $0.available == true }
        guard installed.first(where: { $0.name == "comfy" })?.versions?.isEmpty == false else { return false }
        let names = Set(installed.flatMap { $0.capabilities ?? [] })
        return names.isSuperset(of: ["trainer-aitoolkit", "reference-builder", "comfy", "finishing"])
    }

    /// Use the job's immutable UUID as the watchdog claim. Its Comfy prompt ID arrives only after submission.
    private func authorizeTransition(jobID: UUID, podID: String) async throws {
        guard let job = jobs.records.first(where: { $0.id == jobID }), job.podID == podID, job.state == .preparing,
              combinedRenderPod?.pod.id == podID, jobs.permitsDispatch(podID, nil),
              let stopAt = job.ceiling, gpu.estimatedPodCost < stopAt else { throw CancellationError() }
        let claim = job.kind == .render ? job.id.uuidString : job.remoteID
        guard let claim else { throw StudioError.message("Missing watchdog job identity.") }
        try await gpu.requireJobProtection(jobID, remoteID: claim)
        guard combinedRenderPod?.pod.id == podID, jobs.permitsDispatch(podID, nil),
              gpu.watchdogSyncError == nil, gpu.watchdogProtection == .cloudProtected, let status = gpu.watchdogStatus,
              status.runBudgetID == claim, let applied = status.budgetUSD,
              status.estimatedSpentUSD < applied, gpu.estimatedPodCost < applied else {
            throw StudioError.message("The pod has not confirmed this job’s remaining budget.")
        }
    }

    func prepareCombinedRender(jobID: UUID, podID: String) async throws {
        try await prepareProductionService(jobID: jobID, podID: podID, render: true)
    }

    func approveCombinedRender(jobID: UUID, podID: String) async throws {
        try await authorizeTransition(jobID: jobID, podID: podID)
        guard let agent = gpu.agent else { throw CancellationError() }
        let services = try await agent.services()
        guard let comfy = services.first(where: { $0.name == "comfy" }), comfy.active, comfy.activity == "idle",
              comfy.runID == jobID.uuidString, jobs.permitsDispatch(podID, nil),
              combinedRenderPod?.pod.id == podID else {
            throw StudioError.message("The approved renderer is no longer ready for this take.")
        }
    }

    func prepareProductionService(jobID: UUID, podID: String, render: Bool) async throws {
        let workspace = gpu
        let revision = workspace.agentStartRevision
        do {
            if render, await !workspace.reviewRenderLicence() { throw CancellationError() }
            guard let agent = workspace.agent, combinedRenderPod?.pod.id == podID, jobs.permitsDispatch(podID, nil),
                  jobs.records.contains(where: { $0.id == jobID && $0.podID == podID && $0.state == .preparing })
            else { throw CancellationError() }
            let services = try await agent.services()
            try workspace.requireCurrentAgentStart(revision)
            if render, let comfy = services.first(where: { $0.name == "comfy" && $0.active }),
               comfy.runID == jobID.uuidString, ["preparing", "idle"].contains(comfy.activity) {
                try await authorizeTransition(jobID: jobID, podID: podID)
                try await waitForComfy(agent, jobID: jobID, podID: podID, revision: revision)
                return
            }
            guard !services.contains(where: \.hasGPUWork) else {
                throw StudioError.message("A GPU service is busy or its activity is unknown.")
            }
            try await releaseServices(services, agent: agent, podID: podID, revision: revision)
            try await authorizeTransition(jobID: jobID, podID: podID)
            workspace.beginAppWork()
            defer { workspace.endAppWork() }
            if render {
                let params = try await workspace.paramsWithFreshHubToken(
                    ["run_id": .string(jobID.uuidString)], service: "comfy", agent: agent
                )
                try await authorizeTransition(jobID: jobID, podID: podID)
                try await agent.start("comfy", gpus: [0], params: params)
                try await waitForComfy(agent, jobID: jobID, podID: podID, revision: revision)
            }
        } catch {
            try jobs.waitAfterPreparation(
                jobID,
                podID: podID,
                reason: error is CancellationError ? CocoaError(.userCancelled).localizedDescription
                    : error.localizedDescription,
                spend: workspace.observedProductionSpend(on: podID)
            )
            throw error
        }
    }

    /// Stop idle servers under the old watchdog claim. A running Comfy process can accept another prompt.
    private func releaseServices(
        _ services: [AgentService],
        agent: any PodAgent,
        podID: String,
        revision: Int
    ) async throws {
        let servers = services.filter { $0.active && ["comfy", "vllm"].contains($0.name) }
        for server in servers {
            let armed = try await agent.watchdogStatus()
            try gpu.requireCurrentAgentStart(revision)
            guard armed.armed, armed.state == "armed", armed.podID == podID, armed.canSelfStopPod,
                  armed.estimatedSpentUSD < (armed.budgetUSD ?? 0), jobs.permitsDispatch(podID, nil)
            else { throw StudioError.message("The current service’s spending protection is unconfirmed.") }
            try await agent.stop(server.name)
            try gpu.requireCurrentAgentStart(revision)
        }
        let released = try await agent.services()
        try gpu.requireCurrentAgentStart(revision)
        guard !released.contains(where: { $0.active && $0.name != "tensorboard" }) else {
            throw StudioError.message("The previous GPU service has not released its process group.")
        }
    }

    private func waitForComfy(_ agent: any PodAgent, jobID: UUID, podID: String, revision: Int) async throws {
        while true {
            let services = try await agent.services()
            try gpu.requireCurrentAgentStart(revision)
            guard jobs.permitsDispatch(podID, nil), combinedRenderPod?.pod.id == podID,
                  let service = services.first(where: { $0.name == "comfy" }),
                  service.active, service.runID == jobID.uuidString, service.state == "running",
                  let ceiling = jobs.records.first(where: { $0.id == jobID })?.ceiling,
                  gpu.estimatedPodCost < ceiling else {
                throw StudioError.message("ComfyUI did not become ready on the approved rental. Check its service log.")
            }
            gpu.updateServiceState(services)
            if service.activity == "idle" { return }
            guard service.activity == "preparing" else {
                throw StudioError.message("The pod could not confirm an idle render queue.")
            }
            try await Task.sleep(for: .seconds(2))
        }
    }
}
