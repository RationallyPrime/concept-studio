import ConceptCore
import Foundation

extension StudioSession {
    func makeStills(_ batch: StillBatch, in project: ProductionProject) async throws {
        let jobs = compute.jobs
        guard !demoMode, compute.store.failure == nil, production?.id == project.id,
              !jobs.records.contains(where: { $0.state.occupiesGPU || $0.state == .waiting }),
              let quote = batch.quote, quote == ProductionOperationQuote(rental: compute.rental) else {
            throw StudioError
                .message("Check the current project, render pod and queue in Compute, then review the price again.")
        }
        guard !jobs.records.contains(where: { $0.id == batch.id }) else {
            throw StudioError.message("Check this batch in Compute before sending another request.")
        }
        try project.checkPendingCockpitTake()
        try project.saveStills(batch)
        var job = ComputeJob(id: batch.id, kind: .render, origin: project.directory)
        job.request = .stills
        job.budget = quote.budget
        let queued = try jobs.enqueue(job, in: project.directory)
        try await runStills(queued, in: project)
    }

    private func stillRun(in project: ProductionProject) -> H3CockpitRun {
        let run = H3CockpitRun(project: project.directory, preferences: preferences)
        run.managedRental = compute.rental
        run.computeJobs = compute.jobs
        return run
    }

    func runStills(_ job: ComputeJob, in project: ProductionProject) async throws {
        let run = stillRun(in: project)
        let rental = compute.rental
        var batch = try project.stillBatch(job.id)
        guard batch.submittedAt == nil, batch.pictures.isEmpty else {
            throw StudioError.message("Collect the submitted pictures in Compute.")
        }
        let client: CockpitComfyClient
        let graph: JSONObject
        guard !demoMode, let lease = rental.renderLease,
              let quote = batch.quote, quote == ProductionOperationQuote(rental: rental), job.budget == quote.budget
        else {
            try compute.jobs.cancelWaiting(job.id)
            throw StudioError.message("The approved render pod or price changed. Review a new picture request.")
        }
        try run.admitRender(job.id, at: lease.endpoint, totalCeiling: quote.budget)
        do {
            try await run.prepareRender(job.id, at: lease.endpoint)
            client = try CockpitComfyClient(baseURL: lease.endpoint)
            try await H3ImageGraph.check(batch.graph(), on: client)
            try await run.approveRender(job.id, at: lease.endpoint)
            let source = try await Task.detached(priority: .userInitiated) { [batch] in
                try batch.sourceURL(in: project)
            }.value
            var staged: String?
            if let input = batch.input, let source {
                if batch.parent != nil {
                    staged = try await client.uploadInput(source, digest: input.digest)
                } else {
                    staged = try await rental.installTakeInput(input, file: source, takeID: job.id)
                }
                try await run.approveRender(job.id, at: lease.endpoint)
            }
            guard batch.quote == ProductionOperationQuote(rental: rental),
                  compute.jobs.permitsDispatch(lease.id, nil),
                  compute.jobs.records
                      .contains(where: { $0.id == job.id && $0.state == .preparing && $0.podID == lease.id }) else {
                throw StudioError.message("The approved H3 Image job changed during staging.")
            }
            graph = try batch.graph(stagedName: staged)
            try AtomicFile.write(
                CockpitComfyClient.body(graph: graph, clientID: job.id),
                to: project.stillFolder(job.id).appendingPathComponent("submitted.json")
            )
            try Task.checkCancellation()
            batch.submittedAt = Date()
            try project.saveStills(batch)
            try run.updateRender(job.id, .unknown, detail: "Confirming the H3 Image request.")
        } catch {
            try run.failUnsubmittedRender(job.id, error: error)
            throw error
        }

        do {
            batch.promptID = try await client.submit(graph: graph, clientID: job.id).id
        } catch let error as CockpitPromptRejection {
            try run.updateRender(job.id, .failed, detail: error.localizedDescription)
            throw error
        } catch {
            try Task.checkCancellation()
            batch.promptID = try await client.recoverPromptID(clientID: job.id)
        }
        try await followStills(batch, in: project, client: client, run: run)
    }

    func recoverStills(_ job: ComputeJob, in project: ProductionProject) async throws {
        var batch = try project.stillBatch(job.id)
        if !batch.pictures.isEmpty {
            try compute.jobs.update(
                job.id,
                state: .done,
                detail: "Pictures saved in Cast & World.",
                executionCost: batch.gpuCost
            )
            return
        }
        if batch.isServerless || job.isServerlessRender {
            try await followServerlessStills(batch, in: project)
            return
        }
        // .unknown is durably committed before POST. Even a crash after saving submittedAt
        // is safe to retry while the queue is still in its original preparing state.
        if try compute.jobs.recoverPreparation(job, ifUnsubmitted: {
            guard batch.promptID == nil, job.remoteID == nil else { return false }
            batch.submittedAt = nil
            try project.saveStills(batch)
            return true
        }) { return }
        guard let lease = compute.rental.renderLease, job.podID == lease.id,
              let quote = batch.quote, quote.podID == lease.id, quote.lease == lease.controlNonce,
              quote
                  .combinedStart == (lease.controlNonce == nil ? lease.start.timeIntervalSinceReferenceDate : nil)
        else {
            throw StudioError.message("Restore the original H3 pod to collect these pictures.")
        }
        let client = try CockpitComfyClient(baseURL: lease.endpoint)
        if batch.promptID == nil { batch.promptID = try await client.recoverPromptID(clientID: job.id) }
        try await followStills(batch, in: project, client: client, run: stillRun(in: project))
    }

    private func followStills(
        _ original: StillBatch, in project: ProductionProject, client: CockpitComfyClient, run: H3CockpitRun
    ) async throws {
        var batch = original
        guard let prompt = batch.promptID else {
            throw StudioError
                .message("The picture submission is uncertain. Check the original pod in Compute before trying again.")
        }
        try project.saveStills(batch)
        try run.updateRender(batch.id, .submitted, promptID: prompt, detail: "Making \(batch.seeds.count) picture(s).")
        while true {
            try Task.checkCancellation()
            let history = try await client.reportedHistory(
                promptID: prompt, outputNode: H3ImageGraph.outputNode, keepStageOutputs: false, production: false
            )
            switch history.result {
            case .pending:
                try await Task.sleep(for: .seconds(2))
            case let .stageOutput(files, _, _):
                try run.updateRender(batch.id, .collecting, detail: "Saving pictures in Cast & World.")
                try await batch.collect(files: files, in: project) { try await client.download($0, to: $1) }
                if let record = history.record { batch.measureExecution(record) }
                try project.saveStills(batch)
                try compute.jobs.update(
                    batch.id, state: .done,
                    detail: "Pictures saved in Cast & World. Estimates cover reported GPU execution only.",
                    executionCost: batch.gpuCost
                )
                message = "Pictures saved in Cast & World."
                return
            case let .failed(reason), let .partial(_, reason, _):
                try run.updateRender(batch.id, .failed, detail: reason)
                throw StudioError.message(reason)
            case .completed:
                throw StudioError.message("Check the H3 Image output on the original pod.")
            }
        }
    }
}
