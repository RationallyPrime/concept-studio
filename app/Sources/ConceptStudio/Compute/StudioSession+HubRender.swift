import ConceptCore
import Foundation

extension RunPodServerless.Endpoint {
    var queueURL: URL {
        URL(string: "https://api.runpod.ai/v2")!.appendingPathComponent(endpointID)
    }
}

extension GPUWorkspace {
    var renderTokenKey: String {
        "\(H3VideoVariant.secret).\(runpodKeyFingerprint)"
    }

    func renderEndpointKey(_ route: H3VideoVariant) -> String {
        "ConceptStudio.render.\(runpodKeyFingerprint).\(route.rawValue).\(route.revision)"
    }

    func renderEndpoint(_ route: H3VideoVariant) -> RunPodServerless.Endpoint? {
        preferences.data(forKey: renderEndpointKey(route))
            .flatMap { try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: $0) }
    }
}

extension StudioSession {
    func submitHubRender(
        _ original: TakeRecord, project: ProductionProject, sceneID: String, repositories: String, token: String,
        post: ServerlessPost.Approval? = nil
    ) async throws {
        let jobs = compute.jobs
        guard !demoMode, let provider = gpu.provider as? RunPodProvider, !gpu.hasRunningPod,
              !compute.rental.mayBeBilling,
              !jobs.records.contains(where: { $0.state == .waiting || $0.state.occupiesGPU })
        else {
            throw StudioError.message("Finish the current Compute queue and stop any rental before using serverless.")
        }
        var take = original
        let route = try take.serverlessVariant
        let runpod = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let account = gpu.runpodKeyFingerprint
        let hub = RenderHub(token: token, transport: URLSessionTransport(timeout: 30))
        message = "Checking Hugging Face access and frozen files…"
        try await hub.checkAccess(route)
        let rate = try await runpod.renderRate()
        let budget = rate * H3VideoVariant.timeout / 3600
        guard gpu.runpodKeyFingerprint == account, compute.rental.spendingLimit >= budget else {
            throw StudioError.message("Check the RunPod account and spending limit in Compute.")
        }
        let payload = try await serverlessPayload(
            for: &take, project: project, sceneID: sceneID, hub: hub, repositories: repositories,
            post: post, account: account, rate: rate
        )
        _ = try runpod.submission(payload)
        try Task.checkCancellation()
        try keyStore.save(token, account: gpu.renderTokenKey)
        try await provider.storeSecret(name: H3VideoVariant.secret, value: token)
        message = "Preparing the \(route.rawValue.uppercased()) queue…"
        let endpoint = try await runpod.ensureEndpoint(gpu.renderEndpoint(route), image: H3VideoVariant.renderImage)
        guard gpu.runpodKeyFingerprint == account else { throw StudioError.message("The RunPod account changed.") }
        try gpu.preferences.set(JSONEncoder().encode(endpoint), forKey: gpu.renderEndpointKey(route))
        try await runpod.verifyRenderEndpoint(endpoint, route: route)
        try Task.checkCancellation()
        take.execution.renderEndpoint = endpoint
        take.execution.server = endpoint.queueURL
        take.execution.modelRevisions = [H3VideoVariant.repo: route.revision]
        take.execution.imageDigest = endpoint.image.components(separatedBy: "@").last
        take.cost.approvedHourlyRate = rate
        take.cost.basis = "Serverless execution rate. Startup and idle time are charged separately."
        guard gpu.runpodKeyFingerprint == account, !gpu.hasRunningPod, !compute.rental.mayBeBilling,
              compute.rental.spendingLimit >= budget, jobs.permitsDispatch(nil, endpoint.queueURL) else {
            throw StudioError.message("The Compute account, rental or budget changed during preparation.")
        }
        if let post {
            try post.verify(
                original,
                owner: huggingFace.username,
                account: account,
                rate: rate,
                project: project,
                sceneID: sceneID
            )
        }
        try jobs.enqueueTakes([take], sceneID: sceneID, in: project, budget: budget)
        do {
            try jobs.dispatch(take.id, podID: nil, external: endpoint.queueURL, ceiling: nil, spend: nil)
            take.execution.state = .unknown
            take.execution.submittedAt = Date()
            try project.saveTake(take, sceneID: sceneID)
            try jobs.update(take.id, state: .unknown, detail: "Waiting for RunPod to acknowledge the take.")
            let job = try await runpod.submit(payload, to: endpoint)
            take.execution.promptID = job
            take.execution.state = .submitted
            try project.saveTake(take, sceneID: sceneID)
            try jobs.update(take.id, state: .submitted, remoteID: job, detail: "Queued on RunPod.")
        } catch let refusal as RunPodServerless.SubmissionRejected {
            take.execution.state = .failed
            take.execution.failure = refusal.localizedDescription
            try project.saveTake(take, sceneID: sceneID)
            try jobs.update(take.id, state: .failed, detail: refusal.localizedDescription)
            throw refusal
        } catch {
            if take.execution.submittedAt == nil {
                try jobs.cancelWaiting(take.id)
            }
            throw error
        }
        try await followHubRender(take, project: project, sceneID: sceneID)
    }

    private func serverlessPayload(
        for take: inout TakeRecord, project: ProductionProject, sceneID: String, hub: RenderHub,
        repositories: String, post: ServerlessPost.Approval?, account: String, rate: Double
    ) async throws -> JSONObject {
        let payload: JSONObject
        if let post {
            try project.requireWritableScene(sceneID)
            try post.verify(
                take,
                owner: huggingFace.username,
                account: account,
                rate: rate,
                project: project,
                sceneID: sceneID
            )
            let pins = try await post.plan.pin(hub: hub, client: hubClient)
            payload = try take.prepareHubPost(post.plan, pins: pins)
            take.cost.serverlessQuote = post.price
        } else {
            guard take.operationTitle == nil
            else { throw StudioError.message("Review this operation before sending it.") }
            let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
            let pins = try await hub.pin(&take, in: project, repositories: repos) { try await publishRefPacks($0) }
            take.request.graph = try take.request.draft(forGPU: "NVIDIA RTX PRO 6000 Blackwell Server Edition").nodes
            payload = try take.prepareHubTake(files: pins, directory: project.directory)
        }
        return payload
    }

    func followHubRender(_ original: TakeRecord, project: ProductionProject, sceneID: String) async throws {
        var take = original
        let route = try take.serverlessVariant
        guard let provider = gpu.provider as? RunPodProvider, let endpoint = take.execution.renderEndpoint,
              endpoint == gpu.renderEndpoint(route), let job = take.execution.promptID,
              let row = compute.jobs.records.first(where: { $0.id == take.id }),
              row.externalEndpoint == endpoint.queueURL, row.remoteID == job else {
            throw StudioError.message("Check this submission on the original RunPod account before trying again.")
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let output = try project.attemptFolder(take, sceneID: sceneID).appendingPathComponent("outputs")
        let ext = take.serverlessFileExtension
        let temporary = output.appendingPathComponent(".\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: temporary) }
        var drained = false
        var delivered = false
        do {
            let pages = try await withTaskCancellationHandler {
                try await collectServerlessMovie(
                    client,
                    job: job,
                    endpoint: endpoint,
                    takeID: take.id,
                    output: output
                )
            } onCancel: {
                Task { try? await client.cancel(job, on: endpoint) }
            }
            drained = true
            let file = try await Task.detached(priority: .userInitiated) {
                try pages.assemble(to: temporary)
            }.value
            let media = try await TakeMedia.measure(temporary)
            guard take.accepts(media) else { throw StudioError.message("The returned movie has the wrong timing.") }
            let url = output.appendingPathComponent("take." + ext)
            if FileManager.default.fileExists(atPath: url.path) {
                guard try RunArtifacts.sha256(of: url) == file.sha256 else {
                    throw StudioError.message("A different movie already exists at this take’s destination.")
                }
            } else {
                try FileManager.default.moveItem(at: temporary, to: url)
            }
            take.outputs = try [TakeOutput(
                server: .init(filename: file.path, subfolder: "", type: "output"), role: .playable,
                relativePath: ComputeJobRequest.relative(url, within: project.directory), format: ext,
                byteCount: file.size, digest: file.sha256, downloadedAt: Date(), media: media
            )]
            if let rate = take.cost.approvedHourlyRate,
               let status = try? await client.status(of: job, on: endpoint),
               let milliseconds = status.executionMilliseconds {
                take.cost.gpuCost = rate * Double(milliseconds) / 3_600_000
                take.cost.basis = "Estimated from RunPod execution time. Excludes startup and idle charges."
            }
            take.execution.failure = nil
            take.execution.state = .done
            take.execution.deliveredAt = Date()
            take.execution.observedCompletionAt = Date()
            try project.saveTake(take, sceneID: sceneID)
            delivered = true
            message = "Serverless take saved."
            try compute.jobs.update(take.id, state: .done, detail: message, executionCost: take.cost.gpuCost)
            try? FileManager.default.removeItem(at: output.appendingPathComponent(".stream"))
        } catch {
            if delivered { throw error }
            take.outputs = []
            take.execution.deliveredAt = nil
            let state = await Task { @MainActor in try? await client.status(of: job, on: endpoint) }.value
            if drained || state?.state == .completed {
                // Verification failures are final. A transport or disk interruption can still
                // collect the same job, without reserving the GPU or paying for a replacement.
                let retryable = !drained || error is CocoaError || error is CancellationError
                take.execution.state = retryable ? .retained : .failed
                take.execution.failure = error.localizedDescription
            } else {
                let terminal = state.map { [.cancelled, .timedOut, .failed].contains($0.state) } == true
                take.execution.state = terminal ? .failed : .unknown
                take.execution.failure = state?
                    .error ?? (terminal ? "Serverless job stopped." : "Check the job in Compute.")
            }
            try project.saveTake(take, sceneID: sceneID)
            try compute.jobs.update(take.id, state: take.execution.state, detail: take.execution.failure ?? "")
            throw error
        }
    }

    /// Stream reads consume items. Save each page locally so reconnecting never resubmits a paid job.
    private func collectServerlessMovie(
        _ client: RunPodServerless, job: String, endpoint: RunPodServerless.Endpoint, takeID: UUID, output: URL
    ) async throws -> ServerlessMovie {
        var pages = try ServerlessMovie(output: output)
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
            case .queued, .running:
                if pages.collecting {
                    message = "Receiving the movie…"
                } else if read.state == .queued {
                    message = "Waiting for a 96 GB worker…"
                } else {
                    message = pages.stage == "staging" ? "Verifying Hub inputs…" : "Rendering on RunPod…"
                }
                try compute.jobs.update(takeID, state: pages.collecting ? .collecting : .running, detail: message)
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                let status = try await client.status(of: job, on: endpoint)
                throw StudioError.message(status.error ?? "Serverless job \(read.state.rawValue).")
            }
        }
    }
}
