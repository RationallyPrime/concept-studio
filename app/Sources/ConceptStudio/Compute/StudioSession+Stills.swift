import ConceptCore
import Foundation

extension StudioSession {
    private func stillRun(in project: ProductionProject) -> H3CockpitRun {
        let run = H3CockpitRun(project: project.directory, preferences: preferences)
        run.managedRental = compute.rental
        run.computeJobs = compute.jobs
        return run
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
