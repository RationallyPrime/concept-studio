import ConceptCore
import Foundation

extension StudioSession {
    /// A serverless sequence owns the run task but doesn't use the training pod or edit its dataset.
    var canPrepareTraining: Bool {
        !editing && (!busy || !taskUsesPod)
    }

    func canStartWaitingJob(_ job: ComputeJob) -> Bool {
        job.kind == .training ? canPrepareTraining : !busy
    }

    func dispatchReadyComputeJob() {
        let jobs = compute.jobs
        guard !editing, !demoMode, !gpu.isBusy, compute.swap == nil, jobs.scheduledOn == nil else { return }
        let hasPodWork = jobs.records.contains { $0.state.occupiesGPU && !$0.isServerlessRender }
        let hasServerlessWork = jobs.records.contains { $0.state.occupiesGPU && $0.isServerlessRender }
        let candidate: ComputeJob? = if !hasPodWork, !hasServerlessWork {
            jobs.records.first { $0.state == .waiting }
        } else if !hasPodWork {
            jobs.records.first { $0.state == .waiting && $0.kind != .render }
        } else {
            nil
        }
        guard let job = candidate, canStartWaitingJob(job),
              job.preparationFailure == nil, let request = job.request else { return }
        let grant: ComputeDispatchGrant
        switch request {
        case let .render(_, _, external, _):
            if let external { grant = ComputeDispatchGrant(jobID: job.id, podID: nil, external: external) } else {
                guard let id = compute.rental.renderLease?.id else { return }
                grant = ComputeDispatchGrant(jobID: job.id, podID: id, external: nil)
            }
        case .stills:
            // An existing rental must never pick up a waiting picture batch automatically.
            return
        case .productionTake, .productionFinish, .fittingExamPair:
            guard let id = compute.rental.renderLease?.id else { return }
            grant = ComputeDispatchGrant(jobID: job.id, podID: id, external: nil)
        case .training, .upscale, .reference:
            if job.kind != .referenceBuild, job.originPath != project?.directory.standardizedFileURL.path { return }
            guard gpu.hasRunningPod, let id = gpu.pod?.id, gpu.agentReadyAt != nil,
                  let services = gpu.serviceInventory, !services.contains(where: \.hasGPUWork) else { return }
            grant = ComputeDispatchGrant(jobID: job.id, podID: id, external: nil)
        }
        guard jobs.lastAutomaticAttempt != grant, jobs.permitsDispatch(grant.podID, grant.external) else { return }
        jobs.lastAutomaticAttempt = grant
        runWaitingComputeJob(job, grant: grant)
    }

    func runWaitingComputeJob(_ job: ComputeJob, grant approved: ComputeDispatchGrant? = nil) {
        let nextInLane = compute.jobs.records.first {
            $0.state == .waiting && ($0.kind == .render) == (job.kind == .render)
        }
        guard !demoMode, let next = nextInLane, next.id == job.id, let grant = next.bookmark else {
            errorMessage = "Run the first waiting job, or remove it from the queue."
            return
        }
        guard canStartWaitingJob(next) else { return }
        perform("Preparing " + next.title, gate: busy ? .edit : .run, reporting: next.telemetryOperation) {
            self.compute.jobs.scheduledOn = approved
            defer { self.compute.jobs.scheduledOn = nil }
            let origin = try self.compute.jobs.resolveBookmark(grant)
            let scoped = origin.startAccessingSecurityScopedResource()
            defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
            let restored = try await self.compute.jobs.resolve(next, in: origin, forDispatch: true)
            do { try await self.run(restored, in: origin) } catch is ComputeJobWaiting {
                self.message = "Job queued in Compute. Review the replacement quote."
            }
        }
    }

    private func run(_ job: ComputeJob, in origin: URL) async throws {
        switch job.request {
        case let .training(dataset, output, _, _, _):
            guard project?.directory.standardizedFileURL == origin.standardizedFileURL else {
                throw StudioError.message("Open this adapter to confirm the original recipe and dataset.")
            }
            // The queued job already holds a session work slot. Do not reacquire it during capture.
            await gpu.train(
                datasetRepo: dataset,
                output: output,
                captureLocal: { try await LocalTrainingDataset.prepare(projectFolder: origin) },
                regularizationCaptioning: regularizationCaptioning
            )
        case let .reference(request):
            guard let runID = job.remoteID else { throw StudioError.message("The build has no run ID.") }
            _ = try await gpu.buildReferenceAsset(
                request, in: origin, runID: runID,
                record: { try self.recordReferenceBuild($0, request: request, in: origin) },
                progress: { self.message = $0 }
            )
        case let .upscale(inputs, model, target, folder):
            guard project?.directory.standardizedFileURL == origin.standardizedFileURL else {
                throw StudioError.message("Open this dataset to attach the restored versions to its originals.")
            }
            _ = try await gpu.upscale(
                inputs, model: model, target: target, into: folder,
                record: { try self.recordUpscale($0, in: origin, runFolder: folder, model: model, target: target) },
                progress: { self.message = $0 }
            )
        case .stills:
            try await runStills(job, in: ProductionProject.open(at: origin))
        case .fittingExamPair:
            try await runFittingExamPair(job, in: origin)
        case let .productionTake(sceneID, _), let .productionFinish(sceneID, _):
            try await runProductionTake(job, sceneID: sceneID, origin: origin)
        case let .render(_, _, external, _):
            try job.request?.checkManagedSampling()
            let rental = compute.rental
            guard let endpoint = try await renderEndpoint(external: external) else { return }
            let run: H3CockpitRun
            if let cockpit, cockpit.project.standardizedFileURL == origin.standardizedFileURL { run = cockpit } else {
                run = H3CockpitRun(project: origin, preferences: preferences)
                run.computeJobs = compute.jobs
                run.managedRental = rental
            }
            run.server = endpoint.absoluteString
            run.render(queued: job)
            try await run.waitForRender()
        case nil:
            throw StudioError.message("Open the job’s original screen to confirm its settings.")
        }
    }

    private func runProductionTake(_ job: ComputeJob, sceneID: String, origin: URL) async throws {
        let project = try ProductionProject.open(at: origin)
        try project.requireWritableScene(sceneID)
        guard let request = job.request else { throw CancellationError() }
        let take = try request.productionAttempt(job.id, in: project)
        if take.execution.state == .failed {
            try compute.jobs.update(job.id, state: .failed, detail: take.execution.failure ?? "")
            return
        }
        try H3CockpitGraph.checkStockSampling(in: take.request.graph)
        try project.checkPendingCockpitTake()
        try take.requireQuotedLease(compute.rental)
        if compute.rental.renderLease == nil, !compute.gpu.hasRunningPod {
            guard compute.jobs.scheduledOn == nil else { throw ComputeJobWaiting() }
            workspace = .compute
            if take.request.renderModel == .ltx25 {
                compute.rental.rentalProfile = compute.rental.ltxTemplate?.isValid == true ? .ltxOnly : .h3AndLTX
            }
            showRenderQuote = true
            return
        }
        guard let endpoint = try await renderEndpoint(external: nil) else { return }
        let guardRun = H3CockpitRun(project: origin, preferences: preferences)
        guardRun.computeJobs = compute.jobs
        guardRun.managedRental = compute.rental
        try guardRun.admitRender(job.id, at: endpoint, totalCeiling: take.cost.operationQuote?.budget)
        try await guardRun.prepareRender(job.id, at: endpoint)
        let execution = try TakeRenderer(
            project: project,
            sceneID: sceneID,
            endpoint: endpoint,
            jobs: compute.jobs,
            compute: compute, telemetry: telemetry
        )
        try await execution.submit(take, rental: compute.rental, approve: {
            try await guardRun.approveRender(job.id, at: endpoint)
        })
    }

    private func renderEndpoint(external: URL?) async throws -> URL? {
        let rental = compute.rental
        if let endpoint = external ?? rental.renderLease?.endpoint { return endpoint }
        if compute.jobs.scheduledOn != nil { throw ComputeJobWaiting() }
        if rental.inventory == nil { await rental.refreshOffers() }
        let resume = rental.receipt?.stopped == true
        guard let offer = resume ? rental.resumeOffer : rental.inventory?.offers.first else {
            throw StudioError.message("Choose and approve an H3 render GPU in Compute.")
        }
        await compute.renderStart(rental.quote(offer), resume: resume, confirmSwapOnly: true)
        return nil
    }

    func recordReferenceBuild(
        _ outcome: ReferenceAssetBuildOutcome,
        request: ReferenceAssetBuildRequest,
        in origin: URL
    ) throws {
        if let trigger = request.trigger {
            var state = ProjectAppState.load(from: origin)
            state.referenceConfigs[trigger] = request.config
            state.builtReferenceAssets.removeAll { $0.buildID == outcome.buildID }
            state.builtReferenceAssets.append(BuiltReferenceAsset(
                buildID: outcome.buildID, slug: outcome.slug, trigger: trigger,
                relativeDirectory: outcome.relativeDirectory,
                receipt: outcome.receipt, createdAt: Date()
            ))
            try state.save(to: origin)
            if project?.directory.standardizedFileURL == origin.standardizedFileURL { projectState = state }
        }
        syncProductionAssetDescription(
            from: outcome,
            expectedPreviousDescription: request.priorAssetDescription,
            in: origin
        )
    }
}

extension StudioSession {
    var demoComputeStep: StudioStep? {
        guard gpu.demoMode else { return nil }
        return gpu.runID.isEmpty ? .pods : .monitor
    }

    var hasStoppableCloudWork: Bool {
        gpu.hasRunningPod || gpu.isStopping || compute.hasRecoveryWork || compute.isStarting
            || cockpitPodRental?.mayBeBilling == true || (!demoMode && compute.hasServerlessWork)
    }

    var isStoppingCloudWork: Bool {
        compute.stoppingAll || gpu.isStopping || cockpitPodRental?.stopRequested == true
    }

    func requestStopTrainingPod() {
        Task { [gpu] in
            guard gpu === self.gpu, gpu.hasRunningPod, !gpu.isStopping, !compute.stoppingAll else { return }
            var discardingPendingResult = false
            if gpu.stopNeedsDecision {
                switch await ask(.stopWithPendingResult(losing: gpu.outputsLostByStopping)) {
                case .confirm:
                    await gpu.retrieveResult()
                    guard !gpu.stopNeedsDecision else { return }
                case .alternate: discardingPendingResult = true
                case .cancel: return
                }
            }
            guard gpu === self.gpu else { return }
            await stopTrainingPodOnly(discardingPendingResult: discardingPendingResult)
        }
    }

    /// Stops only the training cloud GPU without cancelling active serverless renders or sequences.
    func stopTrainingPodOnly(discardingPendingResult: Bool = false) async {
        guard !demoMode, !gpu.demoMode, gpu.hasRunningPod else { return }
        for job in compute.jobs.records where job.state == .waiting && job.kind != .render {
            do { try compute.jobs.cancelWaiting(job.id) } catch { errorMessage = error.localizedDescription }
        }
        if taskUsesPod, let task {
            task.cancel()
            await task.value
        }
        await gpu.stopEverything(discardingPendingResult: discardingPendingResult)
    }

    func requestStopEverything() {
        Task { [gpu] in
            guard gpu === self.gpu else { return }
            var discardingPendingResult = false
            if gpu.stopNeedsDecision {
                switch await ask(.stopWithPendingResult(losing: gpu.outputsLostByStopping)) {
                case .confirm:
                    await gpu.retrieveResult()
                    guard !gpu.stopNeedsDecision else { return }
                case .alternate: discardingPendingResult = true
                case .cancel: return
                }
            }
            guard await confirmsRenderLoss(stop: "Stop everything"), gpu === self.gpu else { return }
            await stopEverything(discardingPendingResult: discardingPendingResult)
        }
    }

    /// Names the takes a stop would delete and asks first. False when the person declines, or when the pod or
    /// its takes changed while they were deciding.
    private func confirmsRenderLoss(stop: String) async -> Bool {
        guard !demoMode, let rental = cockpitPodRental, rental.mayBeBilling,
              !rental.temporaryOutputsAtRisk.isEmpty else { return true }
        let id = rental.receipt?.id
        let pending = Set(rental.temporaryOutputsAtRisk)
        return await ask(.stopWithPendingRenders(rental.stopImpact, stop: stop)) == .confirm
            && cockpitPodRental === rental && rental.receipt?.id == id
            && Set(rental.temporaryOutputsAtRisk).isSubset(of: pending)
    }

    /// Stops only the render pod listed under Rental recovery.
    func stopRecoveredRender(podID: String) async {
        guard let rental = cockpitPodRental, rental.receipt?.id == podID,
              await confirmsRenderLoss(stop: "Stop H3 Lab"),
              cockpitPodRental === rental, rental.receipt?.id == podID else { return }
        if await !rental.stop() { errorMessage = rental.problem }
    }

    func stopEverything(discardingPendingResult: Bool = false) async {
        // The shared queue and its project receipts remain real while the demo is open.
        if demoMode || gpu.demoMode {
            let demo = gpu
            guard demo.demoMode else { return }
            await leaveComputerRunning()
            await demo.stopEverything(discardingPendingResult: discardingPendingResult)
            if demo.pod?.status == "EXITED" { demo.message = "Demo GPU stopped. No charges." }
            return
        }
        guard !compute.stoppingAll else { return }
        compute.stoppingAll = true
        defer { compute.stoppingAll = false }
        for job in compute.jobs.records where job.state == .waiting {
            do { try compute.jobs.cancelWaiting(job.id) } catch { errorMessage = error.localizedDescription }
        }
        await stopServerlessWork()
        await compute.cancelAdmission()
        await compute.stopRecoveryPods()
        async let h3Failure = stopRetainedH3()
        await stopTrainingWork(discardingPendingResult: discardingPendingResult)
        if let failure = await h3Failure {
            errorMessage = [errorMessage, failure].compactMap(\.self).joined(separator: "\n\n")
        }
    }

    private func stopRetainedH3() async -> String? {
        guard let cockpitPodRental, cockpitPodRental.mayBeBilling else { return nil }
        if await cockpitPodRental.stop() { return nil }
        return cockpitPodRental.problem ?? "RunPod did not confirm that H3 Lab stopped."
    }
}
