import Foundation

/// Collects paid serverless takes that nothing in the app is following: after a relaunch, or when a connection
/// dropped. It collects movies and saves encoder uploads to the reviewed private cache.
/// It never submits a job or starts a second paid stage.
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
            guard canCollectAutomatically, let row = uncollectedRender(id),
                  await isReadyToReconcileServerless(row),
                  canCollectAutomatically, let current = uncollectedRender(id) else { continue }
            // Nobody may be there to dismiss an error, so it can't hold up a result that expires. It comes back
            // afterwards, unless it only said that this connection was lost.
            let shown = errorMessage
            checkComputeJob(current)
            await task?.value
            compute.automaticCollections[id, default: 0] += 1
            if errorMessage == nil, shown != compute.lostRenderConnection { errorMessage = shown }
        }
    }

    private func isReadyToReconcileServerless(_ row: ComputeJob) async -> Bool {
        if row.request?.isStills == true {
            if row.state == .preparing, row.remoteID == nil {
                guard let saved = savedStillBatch(row) else { return false }
                return saved.promptID == nil
            }
            let job: String? = row.remoteID ?? savedStillBatch(row)?.promptID
            guard let job, !job.isEmpty else {
                return row.state == .unknown && row.serverlessExpiry.map { $0 <= Date() } == true
            }
            return await isTerminalServerlessJob(
                job, endpointURL: row.externalEndpoint, route: .h3Image, expiry: row.serverlessExpiry
            )
        }
        if row.state == .preparing, row.remoteID == nil {
            if row.isServerlessCockpit { return true }
            if case .fittingExamPair = row.request { return true }
            guard let saved = savedTake(row) else { return false }
            if saved.execution.preparingNativeInput == true,
               let encoderJob = saved.execution.promptID, !encoderJob.isEmpty,
               let encoderURL = saved.execution.renderEndpoint?.queueURL {
                return await isTerminalServerlessJob(
                    encoderJob, endpointURL: encoderURL, route: .h3Encoder, expiry: row.serverlessExpiry
                )
            }
            // Interrupted before beginServerlessSubmission armed the POST. Safe to settle without resubmitting.
            return saved.execution.promptID == nil
        }
        let job: String? = row.remoteID ?? savedJobID(row)
        guard let job, !job.isEmpty else {
            // An ambiguous POST without a saved job ID is never repeated; settle only once expired.
            return row.state == .unknown && row.serverlessExpiry.map { $0 <= Date() } == true
        }
        return await isTerminalServerlessJob(
            job, endpointURL: row.externalEndpoint, route: nil, expiry: row.serverlessExpiry
        )
    }

    private func isTerminalServerlessJob(
        _ job: String,
        endpointURL: URL?,
        route: ServerlessRenderRoute?,
        expiry: Date?
    ) async -> Bool {
        guard let provider = gpu.provider as? RunPodProvider,
              let endpoint = gpu.receiptEndpoint(endpointURL, route: route) else { return false }
        // Ask without taking over the app. A render can still have many minutes left.
        let client = RunPodServerless(key: provider.key, transport: provider.transport)
        guard let status = try? await client.status(of: job, on: endpoint, expiry: expiry) else { return false }
        return status.isTerminal
    }

    private func savedStillBatch(_ row: ComputeJob) -> StillBatch? {
        guard let bookmark = row.bookmark, let origin = try? compute.jobs.resolveBookmark(bookmark) else { return nil }
        let scoped = origin.startAccessingSecurityScopedResource()
        defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
        guard let project = try? ProductionProject.open(at: origin) else { return nil }
        return try? project.stillBatch(row.id)
    }

    /// Studio can quit after the take has saved its job ID and before Compute has. Checking the job then restores it.
    private func savedJobID(_ row: ComputeJob) -> String? {
        if case .productionTake = row.request { return savedTake(row)?.execution.promptID }
        if case .productionFinish = row.request { return savedTake(row)?.execution.promptID }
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
        return nil
    }

    private func savedTake(_ row: ComputeJob) -> TakeRecord? {
        guard let bookmark = row.bookmark, let origin = try? compute.jobs.resolveBookmark(bookmark) else { return nil }
        let scoped = origin.startAccessingSecurityScopedResource()
        defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
        guard let project = try? ProductionProject.open(at: origin) else { return nil }
        return try? row.request?.productionAttempt(row.id, in: project)
    }

    /// A question on screen is answered first. Serverless collection never touches a training pod.
    private var canCollectAutomatically: Bool {
        !demoMode && !busy && !editing && !compute.stoppingAll && !compute
            .leaveServerlessRendering && pendingPrompt == nil
    }

    /// Three tries, so a full disk or a missing project doesn't raise the same error all day.
    private func uncollectedRender(_ id: UUID) -> ComputeJob? {
        guard !compute.gaveUpCollecting(id) else { return nil }
        return compute.jobs.records.first { $0.id == id && $0.awaitsAutomaticCollection }
    }
}

extension ComputeJob {
    /// RunPod keeps a finished result for 30 minutes. An older one is left for Collect in Compute.
    var awaitsAutomaticCollection: Bool {
        guard isServerlessRender,
              remoteID?.isEmpty == false || state == .unknown || state == .preparing else { return false }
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
    func gaveUpCollecting(_ id: UUID) -> Bool {
        automaticCollections[id, default: 0] >= 3
    }

    /// A finished result that only the person can still save: Studio gave up, or RunPod drops it within ten minutes.
    func needsCollecting(_ job: ComputeJob, now: Date = .now) -> Bool {
        if gaveUpCollecting(job.id), job.awaitsAutomaticCollection { return true }
        guard job.state == .retained else { return false }
        return !job.awaitsAutomaticCollection || job.finishedAt.map { now.timeIntervalSince($0) > 1200 } == true
    }

    // periphery:ignore - tests check the Mac stays awake with it
    var keepsMacAwake: Bool {
        awake.isHeld
    }

    func refreshAwake() {
        awake.hold(isStarting || pendingTrainingName != nil || gpu.hasRunningPod || rental.mayBeBilling ||
            !gpu.strayPods.isEmpty || store.records.training?.pod.isRunning == true ||
            buildingServerless || jobs.records.contains(where: \.needsMacAwake))
    }
}
