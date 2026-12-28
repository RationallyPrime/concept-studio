import Foundation

/// Collects paid serverless takes that nothing in the app is following: after a relaunch, or when a connection
/// dropped. It only reads and downloads. It never submits a job or starts a second paid stage.
extension StudioSession {
    func collectServerlessRenders(every pause: Duration = .seconds(30)) async {
        while !Task.isCancelled {
            await collectFinishedServerlessRenders()
            compute.refreshAwake()
            try? await Task.sleep(for: pause)
        }
    }

    func collectFinishedServerlessRenders() async {
        for id in compute.jobs.records.filter(\.awaitsAutomaticCollection).map(\.id) {
            guard canCollectAutomatically, let row = uncollectedRender(id), let job = row.remoteID ?? savedJobID(row),
                  let provider = gpu.provider as? RunPodProvider,
                  let endpoint = gpu.receiptEndpoint(row.externalEndpoint) else { continue }
            // Ask without taking over the app. A render can still have many minutes left.
            let client = RunPodServerless(key: provider.key, transport: provider.transport)
            guard let status = try? await client.status(of: job, on: endpoint, expiry: row.serverlessExpiry),
                  status.isTerminal, canCollectAutomatically, let current = uncollectedRender(id) else { continue }
            compute.automaticCollections[id, default: 0] += 1
            // Nobody may be there to dismiss an error, so it can't hold up a result that expires. It comes back
            // afterwards, unless it only said that this connection was lost.
            let shown = errorMessage
            checkComputeJob(current)
            await task?.value
            if errorMessage == nil, shown != compute.lostRenderConnection { errorMessage = shown }
        }
    }

    /// Studio can quit after the take has saved its job ID and before Compute has. Checking the job then restores it.
    private func savedJobID(_ row: ComputeJob) -> String? {
        guard let bookmark = row.bookmark, let origin = try? compute.jobs.resolveBookmark(bookmark) else { return nil }
        let scoped = origin.startAccessingSecurityScopedResource()
        defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
        if row.isServerlessCockpit {
            guard let receipt = try? CockpitReceipt.read(in: origin), receipt.takeID == row.id,
                  receipt.queue?.queueURL == row.externalEndpoint else { return nil }
            return receipt.promptID
        }
        if case let .fittingExamPair(approval) = row.request {
            return try? approval.pendingFittingTake(for: row, in: origin)?.promptID
        }
        guard let project = try? ProductionProject.open(at: origin) else { return nil }
        return try? row.request?.productionAttempt(row.id, in: project).execution.promptID
    }

    /// A question on screen is answered first.
    private var canCollectAutomatically: Bool {
        !demoMode && !busy && !editing && !gpu.isBusy && !compute.stoppingAll && !compute
            .leaveServerlessRendering && pendingPrompt == nil
    }

    /// Three tries, so a full disk or a missing project doesn't raise the same error all day.
    private func uncollectedRender(_ id: UUID) -> ComputeJob? {
        guard compute.automaticCollections[id, default: 0] < 3 else { return nil }
        return compute.jobs.records.first { $0.id == id && $0.awaitsAutomaticCollection }
    }
}

extension ComputeJob {
    /// RunPod keeps a finished result for 30 minutes. An older one is left for Collect in Compute.
    var awaitsAutomaticCollection: Bool {
        guard isServerlessRender, remoteID?.isEmpty == false || state == .unknown else { return false }
        return state.occupiesGPU || state == .retained && finishedAt.map { $0.timeIntervalSinceNow > -1800 } == true
    }

    /// A job that never got an answer must not keep the Mac awake for good, so this ends when the job expires.
    var needsMacAwake: Bool {
        if state == .retained { return awaitsAutomaticCollection }
        guard isServerlessRender, state.occupiesGPU else { return false }
        return (serverlessExpiry ?? startedAt?.addingTimeInterval(3600)).map { $0 > Date() } == true
    }
}

extension ComputeService {
    var keepsMacAwake: Bool {
        awake.isHeld
    }

    func refreshAwake() {
        awake.hold(isStarting || pendingTrainingName != nil || gpu.hasRunningPod || rental.mayBeBilling ||
            !gpu.strayPods.isEmpty || store.records.training?.pod.isRunning == true ||
            buildingServerless || jobs.records.contains(where: \.needsMacAwake))
    }
}
