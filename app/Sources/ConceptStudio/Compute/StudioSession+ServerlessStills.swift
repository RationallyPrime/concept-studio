import ConceptCore
import Foundation

private struct StoppedStillBatch: LocalizedError {
    let status: RunPodServerless.JobState
    var errorDescription: String? {
        "Serverless still batch \(status.rawValue)."
    }
}

extension StudioSession {
    /// Submit one or four H3 Image stills (text, edit, or compiled visual RefPack) through the isolated
    /// `.h3Image` RunPod Serverless queue. Runs beside an active training pod without holding its idle stop.
    func submitServerlessStills(
        _ original: StillBatch,
        in project: ProductionProject,
        repositories: String = "",
        token: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30),
        publication: RefPackPublishing.Review? = nil
    ) async throws {
        let route = ServerlessRenderRoute.h3Image
        let image = try route.image()
        let jobs = compute.jobs
        let provider = try requireServerlessComputeReady()
        guard !jobs.hasUncollectedRetainedStills(in: project.directory) else {
            throw StudioError.message("Collect the finished H3 Image batch in Compute before sending another.")
        }
        guard !jobs.records.contains(where: { $0.id == original.id }) else {
            throw StudioError.message("Check this H3 Image batch in Compute before sending another request.")
        }
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw StudioError.message("Paste a Hugging Face read token first.")
        }

        var batch = original
        let account = gpu.runpodKeyFingerprint
        let runpod = RunPodServerless(
            key: provider.key, transport: provider.transport, render: route
        )
        let hub = RenderHub(token: trimmedToken, transport: hubTransport)
        message = "Checking Hugging Face access and frozen files…"
        try await hub.checkAccess(route)
        let rate = try await runpod.renderRate()
        try requireServerlessAccount(account)

        let files = try await pinStillInputs(
            &batch, in: project, hub: hub, repositories: repositories, publication: publication
        )
        let payload = try batch.prepareHubStills(files: files, directory: project.directory)
        _ = try runpod.submission(payload)
        try Task.checkCancellation()

        try requireServerlessAccount(account)
        try await storeRenderToken(trimmedToken, provider: provider)
        try requireServerlessAccount(account)
        message = "Preparing the H3 Image queue…"
        let endpointKey = gpu.renderEndpointKey(route)
        let endpoint = try await runpod.ensureEndpoint(
            gpu.renderEndpoint(route), image: image
        )
        try requireServerlessAccount(account)
        try gpu.preferences.set(JSONEncoder().encode(endpoint), forKey: endpointKey)
        try await runpod.verifyRenderEndpoint(endpoint, route: route)
        try Task.checkCancellation()

        batch.renderEndpoint = endpoint
        batch.server = endpoint.queueURL
        batch.modelRevisions = [route.repo: route.revision]
        batch.imageDigest = endpoint.image.components(separatedBy: "@").last
        batch.approvedHourlyRate = rate
        batch.costBasis = "Serverless execution rate. Startup and idle time are charged separately."
        guard gpu.runpodKeyFingerprint == account, !compute.rental.mayBeBilling,
              jobs.permitsDispatch(nil, endpoint.queueURL) else {
            throw StudioError.message("The Compute account, rental or queue changed during preparation.")
        }

        let submitted = try await startHubStillJob(
            batch, in: project, runpod: runpod, endpoint: endpoint, payload: payload
        )
        try await followServerlessStills(submitted, in: project)
    }

    private func pinStillInputs(
        _ batch: inout StillBatch,
        in project: ProductionProject,
        hub: RenderHub,
        repositories: String,
        publication: RefPackPublishing.Review?
    ) async throws -> [String: RenderHubFile] {
        let digests = batch.requiredRefPackDigests
        guard !digests.isEmpty else { return [:] }
        let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        let known = repos + [batch.input?.publishedRepo].compactMap(\.self)
        var origins = batch.input?.hubSources ?? []
        origins += project.refPackOrigins(holding: digests.subtracting(origins.map(\.sha256)))
        var uploaded: String?
        do {
            let pins = try await hub.resolve(digests, repositories: known, origins: origins, allowMissing: true)
            guard pins.count < digests.count else { return pins }
            let missing = digests.subtracting(pins.keys)
            let local = project.refPacksPendingPublication(for: batch.routes, matching: missing)
            let added = local.isEmpty ? [] : try await publishRefPacks(local, approved: publication)
            if let destination = added.first?.repo {
                let names = local.map(\.record.name).joined(separator: ", ")
                uploaded = "\(names) \(local.count == 1 ? "was" : "were") uploaded to your private repo \(destination) "
                    + "and \(local.count == 1 ? "stays" : "stay") there."
                origins += added
                let existing = batch.input?.hubSources ?? []
                batch.input?.hubSources = existing + added
            }
            return try await hub.resolve(digests, repositories: known, origins: origins)
        } catch let blocked as RenderHubUnreadable {
            guard let uploaded else {
                throw StudioError.message("\(blocked.localizedDescription) Nothing was uploaded or rented.")
            }
            throw StudioError.message(
                "\(uploaded) \(blocked.localizedDescription) Nothing uploads twice, and nothing was rented."
            )
        }
    }

    private func startHubStillJob(
        _ prepared: StillBatch,
        in project: ProductionProject,
        runpod: RunPodServerless,
        endpoint: RunPodServerless.Endpoint,
        payload: JSONObject
    ) async throws -> StillBatch {
        var batch = prepared
        let jobs = compute.jobs
        try project.saveStills(batch)
        var job = ComputeJob(id: batch.id, kind: .render, origin: project.directory)
        job.request = .stills
        _ = try jobs.enqueue(job, in: project.directory)
        do {
            try jobs.dispatch(batch.id, podID: nil, external: endpoint.queueURL, ceiling: nil, spend: nil)
            batch.state = .unknown
            batch.submittedAt = Date()
            try project.saveStills(batch)
            let transportWait = (runpod.transport as? URLSessionTransport)?.timeout ?? 600
            try jobs.beginServerlessSubmission(batch.id, lifetime: transportWait + runpod.lifetime)
            let remote = try await Task { try await runpod.submit(payload, to: endpoint) }.value
            batch.promptID = remote
            batch.state = .submitted
            try project.saveStills(batch)
            try jobs.update(
                batch.id, state: .submitted, remoteID: remote,
                detail: "Queued \(batch.seeds.count) H3 Image picture(s) on RunPod."
            )
        } catch let refusal as RunPodServerless.SubmissionRejected {
            batch.state = .failed
            batch.failure = refusal.localizedDescription
            try project.saveStills(batch)
            try jobs.update(batch.id, state: .failed, detail: refusal.localizedDescription)
            throw refusal
        } catch {
            if batch.submittedAt == nil {
                if let row = jobs.records.first(where: { $0.id == batch.id }), row.state == .waiting {
                    try jobs.cancelWaiting(batch.id)
                } else if let row = jobs.records.first(where: { $0.id == batch.id }),
                          row.state == .preparing, row.remoteID == nil {
                    let detail = "Interrupted before submitting the H3 Image batch."
                    batch.state = .failed
                    batch.failure = detail
                    try? project.saveStills(batch)
                    try? jobs.update(batch.id, state: .failed, detail: detail)
                }
            }
            throw error
        }
        return batch
    }

    func followServerlessStills(
        _ original: StillBatch,
        in project: ProductionProject
    ) async throws {
        var batch = original
        if !batch.pictures.isEmpty {
            try compute.jobs.update(
                batch.id, state: .done, detail: "Pictures saved in Cast & World.", executionCost: batch.gpuCost
            )
            return
        }
        if try settleMissingStillID(batch, in: project) { return }
        let (endpoint, job) = try savedHubStillJob(batch)
        let folder = try project.stillFolder(batch.id)
        var pages = try ServerlessMovie(output: folder)
        try await pages.recoverStillManifest(prefix: "still-\(batch.id.uuidString)", count: batch.seeds.count)
        // Collect complete local pages even after RunPod expires the stream or its queue disappears.
        if !pages.drained, let row = compute.jobs.records.first(where: { $0.id == batch.id }),
           row.state == .retained, row.finishedAt != nil, !row.awaitsAutomaticCollection {
            let detail = "The RunPod collection window expired without a complete picture batch. "
                + "Review a new batch in Cast & World if needed. The first run may have been billed."
            batch.state = .failed
            batch.failure = detail
            try project.saveStills(batch)
            try compute.jobs.update(batch.id, state: .failed, detail: detail, executionCost: batch.gpuCost)
            message = detail
            return
        }
        let client: RunPodServerless? = if pages.drained {
            nil
        } else {
            try stillCollectionClient(endpoint: endpoint)
        }

        var delivered = false
        do {
            if let client {
                pages = try await collectServerlessStillStream(
                    client, job: job, endpoint: endpoint, batchID: batch.id, folder: folder
                )
            }
            let collected = try await pages.collectStills(batch, in: project)
            batch.pictures = collected.pictures
            batch.workerTiming = collected.timing
            let status = try? await client?.status(of: job, on: endpoint)
            batch.recordServerlessExecution(status)
            batch.failure = nil
            batch.state = .done
            batch.completedAt = Date()
            try project.saveStills(batch)
            delivered = true
            message = "Pictures saved in Cast & World."
            try compute.jobs.update(
                batch.id,
                state: .done,
                detail: "Pictures saved in Cast & World. Estimates cover reported GPU execution only.",
                executionCost: batch.gpuCost
            )
            try? FileManager.default.removeItem(at: folder.appendingPathComponent(".stream"))
        } catch {
            if delivered { throw error }
            try await settleStillFailure(
                &batch, error: error, client: client, job: job, endpoint: endpoint, pages: pages, in: project
            )
            throw error
        }
    }

    private func settleStillFailure(
        _ batch: inout StillBatch,
        error: any Error,
        client: RunPodServerless?,
        job: String,
        endpoint: RunPodServerless.Endpoint,
        pages: ServerlessMovie,
        in project: ProductionProject
    ) async throws {
        if Task.isCancelled, !compute.leaveServerlessRendering,
           compute.jobs.records.first(where: { $0.id == batch.id })?.canRequestHubStop == true {
            do {
                let id = batch.id
                try await Task { @MainActor in try await self.requestHubStop(id) }.value
            } catch {
                errorMessage = "RunPod did not confirm the stop. Check Compute. " + Self.describe(error)
            }
        }
        batch.pictures = []
        batch.completedAt = nil
        let expiry = compute.jobs.records.first { $0.id == batch.id }?.serverlessExpiry
        let state = await Task { @MainActor in
            try? await client?.status(of: job, on: endpoint, expiry: expiry)
        }.value
        batch.recordServerlessExecution(state)
        let finalState: ComputeJob.State
        if pages.drained || (state?.state == .completed && !(error is StoppedStillBatch)) {
            let retryable = !pages.drained || error is CocoaError || error is CancellationError
            finalState = retryable ? .retained : .failed
            batch.failure = error.localizedDescription
        } else {
            let terminal = error is StoppedStillBatch || state
                .map { [.cancelled, .timedOut, .failed].contains($0.state) } == true
            finalState = terminal ? .failed : .unknown
            batch.failure = state?.error
                ?? (terminal ? error.localizedDescription : "Check the H3 Image batch in Compute.")
        }
        batch.state = finalState
        if [.retained, .unknown].contains(finalState) {
            compute.lostRenderConnection = Self.describe(error)
        }
        try project.saveStills(batch)
        try compute.jobs.update(
            batch.id, state: finalState, detail: batch.failure ?? "", executionCost: batch.gpuCost
        )
    }

    func stopSavedServerlessStills(
        _ row: ComputeJob
    ) async throws {
        guard let bookmark = row.bookmark else {
            throw StudioError.message("Open the original project to check the H3 Image batch.")
        }
        let origin = try compute.jobs.resolveBookmark(bookmark)
        let scoped = origin.startAccessingSecurityScopedResource()
        defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
        let project = try ProductionProject.open(at: origin)
        var batch = try project.stillBatch(row.id)
        if !batch.pictures.isEmpty || batch.state == .failed || batch.state == .retained {
            let finalState: ComputeJob.State = !batch.pictures.isEmpty ? .done : (batch.state ?? .failed)
            try compute.jobs.update(row.id, state: finalState, executionCost: batch.gpuCost)
            return
        }
        if batch.promptID == nil {
            try await followServerlessStills(batch, in: project)
            return
        }
        let (endpoint, job) = try savedHubStillJob(batch)
        let client = try stillCollectionClient(endpoint: endpoint)
        if row.stopRequested != true, try await client.cancel(job, on: endpoint) {
            try compute.jobs.confirmStopRequest(row.id)
        }
        let status = try await client.status(of: job, on: endpoint, expiry: row.serverlessExpiry)
        let finalState: ComputeJob.State
        switch status.state {
        case .completed:
            finalState = .retained
            batch.failure = "Finished before the stop. Collect the pictures in Compute promptly."
        case .cancelled, .failed, .timedOut:
            finalState = .failed
            batch.failure = status.error ?? StoppedStillBatch(status: status.state).localizedDescription
        case .running, .queued, .unknown:
            throw StudioError.message("Stop requested. Check Compute for confirmation. RunPod may still be billing.")
        }
        batch.state = finalState
        batch.recordServerlessExecution(status)
        try project.saveStills(batch)
        try compute.jobs.update(
            row.id, state: finalState, detail: batch.failure ?? "", executionCost: batch.gpuCost
        )
    }

    private func stillCollectionClient(
        endpoint: RunPodServerless.Endpoint
    ) throws -> RunPodServerless {
        guard let provider = gpu.provider as? RunPodProvider,
              gpu.receiptEndpoint(endpoint.queueURL, route: .h3Image) != nil else {
            throw StudioError.message("Check this H3 Image batch on the original RunPod account before trying again.")
        }
        return RunPodServerless(key: provider.key, transport: provider.transport, render: .h3Image)
    }

    private func savedHubStillJob(_ batch: StillBatch) throws -> (RunPodServerless.Endpoint, String) {
        guard let endpoint = batch.renderEndpoint, let job = batch.promptID,
              let row = compute.jobs.records.first(where: { $0.id == batch.id }),
              row.externalEndpoint == endpoint.queueURL, batch.server == endpoint.queueURL,
              !job.isEmpty, row.remoteID == job || (row.remoteID == nil && row.state == .unknown) else {
            throw StudioError
                .message("Check this H3 Image submission on the original RunPod account before trying again.")
        }
        if row.remoteID == nil {
            try compute.jobs.update(row.id, state: .submitted, remoteID: job, detail: "Reconnected to the saved job.")
        }
        return (endpoint, job)
    }

    private func settleMissingStillID(_ original: StillBatch, in project: ProductionProject) throws -> Bool {
        var batch = original
        guard batch.promptID == nil,
              let row = compute.jobs.records.first(where: { $0.id == batch.id }),
              row.isServerlessRender, row.remoteID == nil,
              row.externalEndpoint == batch.renderEndpoint?.queueURL,
              row.externalEndpoint == batch.server else { return false }
        let unsubmitted = row.state == .preparing
        guard unsubmitted || (row.state == .unknown && row.serverlessExpiry.map { $0 <= Date() } == true) else {
            throw StudioError.message("No job ID received. Check RunPod before retrying. This batch may be billing.")
        }
        let detail = unsubmitted ? "Interrupted before submitting the H3 Image batch."
            : "The submission expired without a job ID. RunPod may have billed one run."
        batch.state = .failed
        batch.failure = detail
        try project.saveStills(batch)
        try compute.jobs.update(batch.id, state: .failed, detail: detail, executionCost: batch.gpuCost)
        return true
    }

    private func collectServerlessStillStream(
        _ client: RunPodServerless,
        job: String,
        endpoint: RunPodServerless.Endpoint,
        batchID: UUID,
        folder: URL
    ) async throws -> ServerlessMovie {
        var pages = try ServerlessMovie(output: folder)
        if pages.drained { return pages }
        var completed = false
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: job, on: endpoint)
            try pages.save(read.items)
            switch read.state {
            case .completed:
                if completed, read.items.isEmpty {
                    try pages.finish()
                    return pages
                }
                completed = true
            case .queued, .running, .unknown:
                if read.state == .unknown {
                    message = "Waiting for RunPod to confirm the H3 Image status…"
                } else if pages.collecting {
                    message = "Receiving H3 Image pictures…"
                } else if read.state == .queued {
                    message = "Waiting for the H3 Image worker…"
                } else {
                    message = pages.stage == "staging"
                        ? "Verifying H3 Image inputs…" : "Making H3 Image pictures on RunPod…"
                }
                let state: ComputeJob.State = if read.state == .unknown {
                    .unknown
                } else {
                    pages.collecting ? .collecting : .running
                }
                try compute.jobs.update(batchID, state: state, detail: message)
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                throw StoppedStillBatch(status: read.state)
            }
        }
    }
}
