import ConceptCore
import Foundation

extension StudioSession {
    /// Checking a saved job can rescue a paid movie. It cannot start the next paid take.
    func recoverFittingExamPair(_ job: ComputeJob, in folder: URL, stop: Bool = false) async throws {
        guard case let .fittingExamPair(approval) = job.request else {
            throw StudioError.message("Restore the fitting exam receipt.")
        }
        guard approval.serverless != nil else {
            try await recoverLegacyFittingTake(job, approval: approval, in: folder)
            return
        }
        guard let take = try approval.pendingFittingTake(for: job, in: folder) else {
            try settleFittingPair(job, approval: approval, in: folder)
            return
        }
        if take.promptID == nil {
            guard job.remoteID == nil, job.state == .preparing ||
                (job.state == .unknown && job.serverlessExpiry.map { $0 <= Date() } == true) else {
                throw StudioError.message("No job ID received. Check RunPod before retrying. This take may be billing.")
            }
            var exam = try approval.load(in: folder)
            try exam.finishSubmission(for: take.blindCode, in: folder, status: nil)
            let notice = job.state == .preparing ? "Interrupted before submitting. Review the remaining fitting take."
                : "The fitting request expired without an ID. RunPod may have billed this take."
            try compute.jobs.update(
                job.id, state: .failed, detail: notice,
                executionCost: job.state == .preparing ? approval.cost(for: job, in: exam) : nil
            )
            return
        }
        try await collectFittingTake(job, approval: approval, in: folder, stop: stop)
        if compute.jobs.records.first(where: { $0.id == job.id })?.state != .failed {
            try settleFittingPair(job, approval: approval, in: folder)
        }
    }

    func collectFittingTake(
        _ job: ComputeJob, approval: FittingExam.ApprovedPairRender, in folder: URL, stop: Bool = false
    ) async throws {
        guard let quote = approval.serverless,
              let take = try approval.pendingFittingTake(for: job, in: folder),
              let receipt = take.serverless, let remote = take.promptID, receipt.remoteID == remote,
              job.externalEndpoint == receipt.endpoint.queueURL,
              job.remoteID == remote || (job.remoteID == nil && job.state == .unknown) else {
            throw StudioError.message("Check the saved fitting exam receipt before collecting.")
        }
        if job.remoteID == nil {
            try compute.jobs.update(job.id, state: .submitted, remoteID: remote, detail: "Reconnected to RunPod.")
        }
        let endpoint = receipt.endpoint
        let exam = try approval.load(in: folder)
        let output = try exam.storageDirectory(in: folder).appendingPathComponent("queue/\(receipt.attempt)")
        var pages = try ServerlessMovie(output: output)
        try await pages.recoverManifest(for: "mp4")
        var client: RunPodServerless?
        if !pages.drained {
            try requireServerlessAccount(quote.price.account)
            guard let provider = gpu.provider as? RunPodProvider,
                  gpu.receiptEndpoint(job.externalEndpoint, route: .ref2va) != nil else {
                throw StudioError.message("Check the original RunPod account and fitting queue.")
            }
            let api = RunPodServerless(key: provider.key, transport: provider.transport, render: .ref2va)
            client = api
            if stop {
                if job.stopRequested != true, try await api.cancel(remote, on: endpoint) {
                    try compute.jobs.confirmStopRequest(job.id)
                }
                let status = try await api.status(of: remote, on: endpoint, expiry: job.serverlessExpiry)
                guard status.isTerminal else {
                    throw StudioError.message("Wait for RunPod to confirm the stop. This fitting take may be billing.")
                }
                if status.state != .completed {
                    try closeFittingTicket(job, approval: approval, in: folder, take: take, status: status)
                    return
                }
            }
        }
        let temporary = output.appendingPathComponent(UUID().uuidString + ".mp4")
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            if let client {
                pages = try await collectServerlessMovie(
                    client, job: remote, endpoint: endpoint, takeID: job.id, output: output
                )
            }
            let status = try? await client?.status(of: remote, on: endpoint)
            let file = try await verifyFittingMovie(pages, at: temporary, frames: approval.frames)
            var updated = try approval.load(in: folder)
            guard updated.take(forCode: take.blindCode) == take else {
                throw StudioError.message("The saved fitting take changed during collection.")
            }
            try await updated.importOutput(forCode: take.blindCode, from: temporary, in: folder)
            guard updated.take(forCode: take.blindCode)?.recordedOutput?.sha256 == file.sha256 else {
                throw StudioError.message("The fitting movie changed during collection.")
            }
            try updated.finishSubmission(for: take.blindCode, in: folder, status: status)
            try? FileManager.default.removeItem(at: output)
        } catch {
            if Task.isCancelled, !compute.leaveServerlessRendering,
               compute.jobs.records.first(where: { $0.id == job.id })?.canRequestHubStop == true {
                try? await Task { try await self.requestHubStop(job.id) }.value
            }
            let status = await Task { [client] in
                try? await client?.status(of: remote, on: endpoint, expiry: job.serverlessExpiry)
            }.value
            let invalid = pages.drained && !(error is CocoaError || error is CancellationError)
            if invalid || error is StoppedRender || (status?.isTerminal == true && status?.state != .completed) {
                try closeFittingTicket(job, approval: approval, in: folder, take: take, status: status)
            } else {
                let state: ComputeJob.State = pages.drained || status?.state == .completed ? .retained : .unknown
                try compute.jobs.update(
                    job.id, state: state, detail: "Collect the saved fitting request in Compute. No repeat submitted."
                )
            }
            throw StudioError.message("The fitting take was interrupted. Check its saved request in Compute.")
        }
    }

    private func verifyFittingMovie(_ pages: ServerlessMovie, at temporary: URL, frames: Int) async throws -> RunFile {
        let file = try await Task.detached(priority: .userInitiated) {
            try pages.assemble(to: temporary)
        }.value
        let media = try await TakeMedia.measure(temporary)
        guard let first = media.presentationTimes.first,
              media.matchesClock(count: frames, fps: 24, startingAt: first) else {
            throw StudioError.message("The returned fitting movie has the wrong duration.")
        }
        return file
    }

    private func closeFittingTicket(
        _ job: ComputeJob, approval: FittingExam.ApprovedPairRender, in folder: URL,
        take: FittingExam.PlannedTake, status: RunPodServerless.Job?
    ) throws {
        var exam = try approval.load(in: folder)
        try exam.finishSubmission(for: take.blindCode, in: folder, status: status)
        try compute.jobs.update(
            job.id, state: .failed, detail: "The fitting job stopped. Any completed movies remain saved.",
            executionCost: approval.cost(for: job, in: exam)
        )
    }

    /// An existing Comfy ticket belongs to its original lease. Never rent or submit during recovery.
    private func recoverLegacyFittingTake(
        _ job: ComputeJob, approval: FittingExam.ApprovedPairRender, in folder: URL
    ) async throws {
        var exam = try approval.load(in: folder)
        let (_, takes) = try exam.verifyApprovedRender(
            approval, in: folder, allowRecordedApprovedTakes: true, requireCollectedOutputsIntact: false
        )
        for take in takes where take.hasPendingSubmission && take.recordedOutput == nil {
            guard let quote = approval.quote, let lease = compute.rental.renderLease, job.podID == lease.id,
                  quote.podID == lease.id, quote.lease == lease.controlNonce,
                  quote.combinedStart == (lease.controlNonce == nil ? lease.start.timeIntervalSinceReferenceDate : nil)
            else { throw StudioError.message("This older job needs its original render lease for collection.") }
            let client = try CockpitComfyClient(baseURL: lease.endpoint)
            var id = take.promptID
            if id == nil, let clientID = take.clientID {
                id = try await client.recoverPromptID(clientID: clientID)
            }
            guard let id else { throw StudioError.message("Check the original fitting submission before retrying.") }
            let (result, _) = try await client.reportedHistory(
                promptID: id, outputNode: "71", keepStageOutputs: true, production: true
            )
            let movie: CockpitComfyMovie
            switch result {
            case .pending: return
            case let .completed(output): movie = output
            case let .stageOutput(files, _, _):
                guard let file = files.first(where: { CockpitComfyClient.isMovie($0.filename) }) ?? files.first else {
                    throw StudioError.message("The original render returned no movie.")
                }
                movie = file
            case .failed, .partial:
                try closeFittingTicket(job, approval: approval, in: folder, take: take, status: nil)
                return
            }
            let ext = (movie.filename as NSString).pathExtension.lowercased()
            let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).\(ext)")
            defer { try? FileManager.default.removeItem(at: file) }
            try await client.download(movie, to: file)
            try await exam.importOutput(forCode: take.blindCode, from: file, in: folder)
            try exam.finishSubmission(for: take.blindCode, in: folder, status: nil)
        }
        try settleFittingPair(job, approval: approval, in: folder)
    }
}
