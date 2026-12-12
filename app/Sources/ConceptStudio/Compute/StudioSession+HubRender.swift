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
        _ original: TakeRecord, project: ProductionProject, sceneID: String, repositories: String, token: String
    ) async throws {
        let jobs = compute.jobs
        guard !demoMode, let provider = gpu.provider as? RunPodProvider, !gpu.hasRunningPod,
              !compute.rental.mayBeBilling,
              !jobs.records.contains(where: { $0.state == .waiting || $0.state.occupiesGPU })
        else {
            throw StudioError.message("Finish the current Compute queue and stop any rental before using serverless.")
        }
        var take = original
        let route = try H3VideoVariant(graph: take.request.graph)
        let runpod = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let account = gpu.runpodKeyFingerprint
        let hub = RenderHub(token: token, transport: URLSessionTransport(timeout: 30))
        message = "Checking Hugging Face access and frozen files…"
        try await hub.checkAccess(route)
        let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
        let pins = try await pinHubFiles(for: &take, in: project, hub: hub, repositories: repos)
        take.request.graph = try take.request.draft(forGPU: "NVIDIA RTX PRO 6000 Blackwell Server Edition").nodes
        let payload = try take.prepareHubTake(files: pins, directory: project.directory)
        _ = try runpod.submission(payload)
        let rate = try await runpod.renderRate()
        let budget = rate * H3VideoVariant.timeout / 3600
        guard gpu.runpodKeyFingerprint == account, compute.rental.spendingLimit >= budget else {
            throw StudioError.message("Check the RunPod account and spending limit in Compute.")
        }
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

    /// Pin every frozen file on the Hub. RefPacks the worker cannot find yet go to the user's
    /// private repo first, before anything is charged.
    private func pinHubFiles(
        for take: inout TakeRecord, in project: ProductionProject, hub: RenderHub, repositories: [String]
    ) async throws -> [String: RenderHubFile] {
        let digests = take.requiredHubDigests
        let known = repositories + take.inputs.compactMap(\.publishedRepo)
        var origins = take.inputs.flatMap { $0.hubSources ?? [] }
        let pins = try await hub.resolve(digests, repositories: known, origins: origins, allowMissing: true)
        guard pins.count < digests.count else { return pins }
        let local = project.refPackBuilds(holding: digests.subtracting(pins.keys))
        let added = local.isEmpty ? [] : try await publishRefPacks(local)
        origins += added
        for index in take.inputs.indices where take.inputs[index].role == "refpack" && !added.isEmpty {
            take.inputs[index].hubSources = (take.inputs[index].hubSources ?? []) + added
        }
        do {
            return try await hub.resolve(digests, repositories: known, origins: origins)
        } catch let error as StudioError where !added.isEmpty {
            throw StudioError.message(
                "The RefPacks are in \(added[0].repo). Give the read token access to that repo, "
                    + "then render again. " + error.localizedDescription
            )
        }
    }

    func followHubRender(_ original: TakeRecord, project: ProductionProject, sceneID: String) async throws {
        var take = original
        let route = try H3VideoVariant(graph: take.request.graph)
        guard let provider = gpu.provider as? RunPodProvider, let endpoint = take.execution.renderEndpoint,
              endpoint == gpu.renderEndpoint(route), let job = take.execution.promptID,
              let row = compute.jobs.records.first(where: { $0.id == take.id }),
              row.externalEndpoint == endpoint.queueURL, row.remoteID == job else {
            throw StudioError.message("Check this submission on the original RunPod account before trying again.")
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let output = try project.attemptFolder(take, sceneID: sceneID).appendingPathComponent("outputs")
        do {
            let file = try await withTaskCancellationHandler {
                try await collectServerlessMovie(client, job: job, endpoint: endpoint, takeID: take.id, output: output)
            } onCancel: {
                Task { try? await client.cancel(job, on: endpoint) }
            }
            let url = output.appendingPathComponent("take.mp4")
            try AtomicFile.write(file.data, to: url)
            let media = try await TakeMedia.measure(url)
            guard take.accepts(media) else { throw StudioError.message("The returned movie has the wrong timing.") }
            take.outputs = try [TakeOutput(
                server: .init(filename: file.file.path, subfolder: "", type: "output"), role: .playable,
                relativePath: ComputeJobRequest.relative(url, within: project.directory), format: "mp4",
                byteCount: file.data.count, digest: file.file.sha256, downloadedAt: Date(), media: media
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
            message = "Serverless take saved."
            try compute.jobs.update(take.id, state: .done, detail: message, executionCost: take.cost.gpuCost)
            try? FileManager.default.removeItem(at: output.appendingPathComponent(".stream"))
        } catch {
            if take.execution.state == .done { throw error }
            let state = await Task { @MainActor in try? await client.status(of: job, on: endpoint) }.value
            let terminal = state.map { [.cancelled, .timedOut, .failed].contains($0.state) } == true
            take.execution.state = terminal ? .failed : .unknown
            take.execution.failure = state?
                .error ?? (terminal ? "Serverless job stopped." : "Check the job in Compute.")
            try project.saveTake(take, sceneID: sceneID)
            try compute.jobs.update(take.id, state: take.execution.state, detail: take.execution.failure ?? "")
            throw error
        }
    }

    /// Stream reads consume items. Save each page locally so reconnecting never resubmits a paid job.
    private func collectServerlessMovie(
        _ client: RunPodServerless, job: String, endpoint: RunPodServerless.Endpoint, takeID: UUID, output: URL
    ) async throws -> (file: RunFile, data: Data) {
        let folder = output.appendingPathComponent(".stream")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var items: [JSONValue] = []
        for page in try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
            where page.hasSuffix(".json") {
            items += try JSONValue(parsing: Data(contentsOf: folder.appendingPathComponent(page))).arrayValue ?? []
        }
        var completed = false
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: job, on: endpoint)
            if !read.items.isEmpty {
                let page = folder.appendingPathComponent(String(format: "%09d.json", items.count))
                try AtomicFile.write(JSONValue.array(read.items).pythonDumpsData(), to: page)
                items += read.items
            }
            switch read.state {
            case .completed:
                if completed, read.items.isEmpty {
                    let files = try GPUWorkspace.decodedServerlessOutputs(items)
                    guard files.count == 1, let file = files.first, file.file.path.hasSuffix(".mp4") else {
                        throw StudioError.message("Expected one MP4 from the render worker.")
                    }
                    return file
                }
                completed = true
            case .queued, .running:
                let collecting = items.contains { $0.objectValue?["chunk"] != nil }
                let stage = items.last(where: { $0.objectValue?["phase"] != nil })?.objectValue?["phase"]?.stringValue
                if collecting {
                    message = "Receiving the movie…"
                } else if read.state == .queued {
                    message = "Waiting for a 96 GB worker…"
                } else {
                    message = stage == "staging" ? "Verifying Hub inputs…" : "Rendering on RunPod…"
                }
                try compute.jobs.update(takeID, state: collecting ? .collecting : .running, detail: message)
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                let status = try await client.status(of: job, on: endpoint)
                throw StudioError.message(status.error ?? "Serverless job \(read.state.rawValue).")
            }
        }
    }
}
