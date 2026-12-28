import ConceptCore
import Foundation

extension StudioSession {
    func checkComputeJob(_ job: ComputeJob) {
        guard job.state.occupiesGPU || job.state == .retained, job.isServerlessRender || !gpu.isBusy else { return }
        perform(
            "Checking " + job.title, reporting: job.telemetryOperation, usesPod: !job.isServerlessRender
        ) {
            if job.isPendingRefPack {
                try await self.checkInterruptedBuild(job, stop: false)
                return
            }
            guard let grant = job.bookmark else { throw StudioError.message("Open the job's original folder.") }
            let origin = try self.compute.jobs.resolveBookmark(grant)
            let scoped = origin.startAccessingSecurityScopedResource()
            defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
            let job = try await self.compute.jobs.resolve(job, in: origin, forDispatch: false)
            if job.kind == .render {
                try await self.trackRecordedRender(job, origin: origin)
            } else {
                await self.gpu.refresh()
                try await self.collectAgentJob(job, origin: origin)
            }
        }
    }

    private func trackRecordedRender(_ job: ComputeJob, origin: URL) async throws {
        if job.isServerlessCockpit {
            try await recoverCockpit(job, in: origin)
            return
        }
        if case .stills = job.request {
            try await recoverStills(job, in: ProductionProject.open(at: origin))
            return
        }
        if case .fittingExamPair = job.request {
            try await recoverFittingExamPair(job, in: origin)
            return
        }
        if let request = job.request, let sceneID = request.productionScene {
            let project = try ProductionProject.open(at: origin)
            var take = try request.productionAttempt(job.id, in: project)
            if [.done, .failed].contains(take.execution.state) {
                try compute.jobs.update(
                    job.id,
                    state: take.execution.state,
                    detail: take.execution.failure ?? "",
                    executionCost: take.cost.gpuCost
                )
                return
            }
            if take.execution.renderEndpoint != nil {
                try await followHubRender(take, project: project, sceneID: sceneID)
                return
            }
            if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
                guard take.execution.submittedAt == nil else { return false }
                take.execution.state = .waiting
                try project.saveTake(take, sceneID: sceneID)
                return true
            }) { return }
            let approved = job.podID.map { RunPodProvider.proxyURL(podID: $0, port: CockpitPodInventory.port) }
                ?? job.externalEndpoint
            guard let endpoint = take.execution.server, approved == endpoint, take.execution.podID == job.podID else {
                throw StudioError.message("Restore this take’s original render lease before collection.")
            }
            let renderer = try TakeRenderer(
                project: project,
                sceneID: sceneID,
                endpoint: endpoint,
                jobs: compute.jobs,
                compute: compute, telemetry: telemetry
            )
            try await renderer.resume(take)
            return
        }
        let run = H3CockpitRun(project: origin, preferences: preferences)
        if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
            if let cockpit, cockpit.project.standardizedFileURL == origin.standardizedFileURL {
                return try cockpit.clearUnsubmittedReceipt(for: job.id)
            }
            return try run.clearUnsubmittedReceipt(for: job.id)
        }) { return }
        run.computeJobs = compute.jobs
        run.managedRental = compute.rental
        guard let endpoint = run.pendingServer, let receipt = run.pendingTakeID, receipt == job.id else {
            if run.completedTakeID == job.id {
                try compute.jobs.update(job.id, state: .done, detail: "Outputs already saved in the original project.")
                return
            }
            throw StudioError.message("This take is waiting for its original ComfyUI receipt.")
        }
        run.server = endpoint
        run.resume()
        try await run.waitForRender()
    }

    private func collectAgentJob(_ job: ComputeJob, origin: URL) async throws {
        let workspace = compute.gpu
        guard let agent = workspace.agent, let runID = job.remoteID, let pod = workspace.pod,
              pod.id == job.podID, workspace.hasRunningPod else {
            throw StudioError.message("Resume this job's original disk and GPU in Compute to collect its files.")
        }
        let revision = workspace.agentStartRevision
        let services = try await agent.services()
        try workspace.requireCurrentAgentStart(revision)
        guard let current = compute.jobs.records.first(where: { $0.id == job.id }),
              current.state.occupiesGPU || current.state == .retained else { return }
        if current.state == .preparing,
           !services.contains(where: \.hasGPUWork) {
            _ = try compute.jobs.recoverPreparation(job)
            return
        }
        if let service = services.first(where: { $0.runID == runID && $0.active }) {
            try workspace.updateComputeJob(job.id, .running, detail: service.name)
            return
        }
        if job.kind == .training {
            if workspace.result?.runID == runID,
               workspace.result?.state == .pending { await workspace.retrieveResult() }
            return
        }
        let files = try await agent.runFiles(runID: runID)
        try workspace.requireCurrentAgentStart(revision)
        if services.contains(where: { $0.runID == runID && $0.state == "failed" }),
           files.isEmpty || (job.kind == .referenceBuild && !files.contains(where: { $0.path == "receipt.json" })) {
            let detail = files.isEmpty ? "The pod reported failure with no outputs."
                : "The reference build failed before producing receipt.json."
            try workspace.updateComputeJob(job.id, .failed, detail: detail)
            return
        }
        guard !files.isEmpty else {
            throw StudioError.message("No output reported yet. Check this job again before submitting another.")
        }
        try workspace.updateComputeJob(job.id, .collecting)
        switch job.request {
        case let .reference(request):
            let built = try await workspace.downloadReferenceAssetOutputs(
                runID: runID,
                slug: request.slug,
                projectDirectory: origin,
                agent: agent
            ) {
                self.message = $0
            }
            try recordReferenceBuild(built, request: request, in: origin)
        case let .upscale(inputs, model, target, folder):
            let outcome = try await workspace.collectUpscale(inputs, runID: runID, into: folder, agent: agent) {
                self.message = $0
            }
            try recordUpscale(outcome, in: origin, runFolder: folder, model: model, target: target)
        default: return
        }
        try workspace.requireCurrentAgentStart(revision)
        try workspace.updateComputeJob(job.id, .done, detail: "Saved to " + origin.lastPathComponent)
    }
}
