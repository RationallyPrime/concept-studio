import ConceptCore
import Foundation

struct NativeH3Input {
    var take: TakeRecord
    var payload: JSONObject
    let path: String

    init(take: TakeRecord, payload: JSONObject) throws {
        self.take = take
        self.payload = payload
        path = try NativeH3Cache.path(payload)
    }
}

struct NativeH3Queue {
    let client: RunPodServerless
    let endpoint: RunPodServerless.Endpoint
    let rate: Double

    func apply(to take: inout TakeRecord) {
        let route = ServerlessRenderRoute.nativeH3
        take.execution.renderEndpoint = endpoint
        take.execution.server = endpoint.queueURL
        var revisions = [route.repo: route.revision]
        if let worker = client.render {
            revisions[worker.repo] = worker.revision
        }
        if take.execution.encoderJob != nil {
            let encoder = ServerlessRenderRoute.h3Encoder
            revisions[encoder.repo] = encoder.revision
        }
        take.execution.modelRevisions = revisions
        take.execution.imageDigest = endpoint.image.components(separatedBy: "@").last
        take.cost.approvedHourlyRate = rate
    }
}

extension StudioSession {
    func submitNativeTakes(
        _ takes: [TakeRecord], project: ProductionProject, sceneID: String, repositories: String,
        token: String, access: HubRenderAccess, owner: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws {
        let provider = try requireServerlessComputeReady()
        try requireServerlessAccount(access.account)
        guard access.route == .h3Renderer || (takes.count == 1 && access.route == .nativeH3),
              try await refPackPublisher() == owner else {
            throw StudioError.message("Review the current Hugging Face account and shot settings.")
        }
        let hub = RenderHub(token: token, transport: hubTransport)
        let cache = try NativeH3Cache(
            repo: RepoID(owner + "/" + NativeH3Cache.name), writer: hubClient(),
            reader: HubClient(token: token, transport: hub.transport)
        )
        var inputs = [NativeH3Input]()
        for var take in takes {
            guard try take.serverlessVariant == .nativeH3, take.execution.retainLatent != true else {
                throw StudioError.message("Review this shot separately before rendering.")
            }
            let payload = try await serverlessPayload(
                for: &take, project: project, sceneID: sceneID, hub: hub, repositories: repositories,
                post: nil, access: access, rate: ServerlessRenderRoute.nativeH3.maximumRate
            )
            try inputs.append(NativeH3Input(take: take, payload: payload))
        }
        try requireServerlessAccount(access.account)
        try await storeRenderToken(token, provider: provider)
        try await renderNative(
            inputs,
            project: project,
            sceneID: sceneID,
            cache: cache,
            account: access.account,
            hub: hub, checkedRoute: access.route
        )
    }

    private func nativeQueue(_ route: ServerlessRenderRoute, account: String) async throws -> NativeH3Queue {
        try requireServerlessAccount(account)
        let provider = try requireServerlessComputeReady()
        let client = RunPodServerless(
            key: provider.key, transport: provider.transport, render: route, readsHub: true
        )
        let rate = try await client.renderRate()
        try requireServerlessAccount(account)
        let endpoint = try await gpu.readyQueue(client, key: gpu.renderEndpointKey(route), image: route.image())
        do { try await client.verifyRenderEndpoint(endpoint, route: route) } catch {
            gpu.releaseQueue(endpoint)
            throw error
        }
        return NativeH3Queue(client: client, endpoint: endpoint, rate: rate)
    }

    func renderNative(
        _ inputs: [NativeH3Input], project: ProductionProject, sceneID: String, cache: NativeH3Cache, account: String,
        hub: RenderHub, checkedRoute: ServerlessRenderRoute
    ) async throws {
        guard var first = inputs.first else { return }
        defer { compute.jobs.nativeStops.subtract(inputs.map(\.take.id)) }
        try await cache.open()
        if inputs.count == 1 {
            first.take.execution.conditioning = try await cache.lookup(first.path)
            if first.take.execution.conditioning == nil {
                if checkedRoute != .nativeH3 { try await hub.checkModel(.nativeH3) }
                let combined = try await nativeQueue(.nativeH3, account: account)
                defer { gpu.releaseQueue(combined.endpoint) }
                let ticket = try await cache.writer.workerUploadTicket(repo: cache.repo)
                first.payload["conditioning_upload"] = .object(ticket)
                combined.apply(to: &first.take)
                try checkNativeDispatch(account, cache: cache)
                let submitted = try await startHubJob(
                    first.take, project: project, sceneID: sceneID, runpod: combined.client,
                    endpoint: combined.endpoint, payload: first.payload
                )
                let path = first.path
                try await followHubRender(submitted, project: project, sceneID: sceneID) { receipt in
                    _ = try await cache.commit(receipt, path: path)
                }
                return
            }
        }
        if checkedRoute != .h3Renderer { try await hub.checkModel(.h3Renderer) }
        let renderer = try await nativeQueue(.h3Renderer, account: account)
        // A sequence needs both queues at once, so neither may lend its place until the last shot is done.
        defer { gpu.releaseQueue(renderer.endpoint) }
        let encoder = inputs.count > 1 ? try await nativeQueue(.h3Encoder, account: account) : nil
        defer { if let encoder { gpu.releaseQueue(encoder.endpoint) } }
        func prepare(_ input: NativeH3Input, previous: UUID?) async throws -> NativeH3Input {
            var input = input
            if let encoder {
                input.take.execution.conditioning = try await cache.lookup(input.path)
                if input.take.execution.conditioning == nil {
                    input.take = try await encodeNative(
                        input, project: project, sceneID: sceneID, queue: encoder, cache: cache,
                        account: account, previous: previous
                    )
                }
            }
            input.payload["conditioning"] = input.take.execution.conditioning?.value
            return input
        }
        do {
            var ready = try await prepare(first, previous: nil)
            for index in inputs.indices {
                try checkNativeDispatch(account, cache: cache)
                renderer.apply(to: &ready.take)
                let submitted = try await startHubJob(
                    ready.take, project: project, sceneID: sceneID, runpod: renderer.client,
                    endpoint: renderer.endpoint, payload: ready.payload
                )
                // The caller owns the foreground render. A preparation error must not discard its movie.
                let next = index + 1
                if next == inputs.count {
                    try await followHubRender(submitted, project: project, sceneID: sceneID)
                    return
                }
                let upcoming = inputs[next]
                async let prepared = prepare(upcoming, previous: submitted.id)
                try await followHubRender(submitted, project: project, sceneID: sceneID)
                ready = try await prepared
                guard !compute.jobs.nativeStops.contains(submitted.id) else { throw CancellationError() }
            }
        } catch {
            guard !compute.leaveServerlessRendering else { throw error }
            // An already prepared successor may have finished before its predecessor failed.
            // Join the child first, then settle any remaining encoder receipt without starting a render.
            let outstanding = Set(inputs.map(\.take.id))
            await Task { @MainActor in
                for row in self.compute.jobs.records where outstanding.contains(row.id) && row.state.occupiesGPU {
                    guard let saved = try? row.request?.productionAttempt(row.id, in: project),
                          saved.execution.preparingNativeInput == true,
                          saved.execution.promptID != nil else { continue }
                    do {
                        try await self.recoverNativeEncoder(saved, project: project, sceneID: sceneID)
                    } catch { self.errorMessage = Self.describe(error) }
                }
            }.value
            throw error
        }
    }

    private func checkNativeDispatch(_ account: String, cache: NativeH3Cache) throws {
        try Task.checkCancellation()
        try requireServerlessAccount(account)
        guard !demoMode,
              !compute.stoppingAll, huggingFace.username == cache.repo.namespace else {
            throw StudioError.message("The account or Compute session changed. Review the sequence again.")
        }
    }

    private func encodeNative(
        _ input: NativeH3Input, project: ProductionProject, sceneID: String, queue: NativeH3Queue,
        cache: NativeH3Cache, account: String, previous: UUID?
    ) async throws -> TakeRecord {
        var payload = input.payload
        payload["reuse"] = nil // Only a render has steps.
        payload["conditioning_upload"] = try await .object(cache.writer.workerUploadTicket(repo: cache.repo))
        try checkNativeDispatch(account, cache: cache)
        var take = input.take
        queue.apply(to: &take)
        take.execution.preparingNativeInput = true
        guard let owner = cache.repo.namespace else { throw CancellationError() }
        take.execution.pendingEncoding = .init(owner: owner, path: input.path)
        take = try await startHubJob(
            take, project: project, sceneID: sceneID, runpod: queue.client, endpoint: queue.endpoint,
            payload: payload, preparingAfter: previous
        )
        guard let job = take.execution.promptID else { throw CancellationError() }
        do {
            let receipt = try await queue.uploadReceipt(job) { receipt in
                take.execution.pendingEncoding?.receipt = receipt
                try project.saveTake(take, sceneID: sceneID)
            }
            let status = try await queue.client.status(of: job, on: queue.endpoint)
            take.cost.encoderCost = status.executionCost(hourlyRate: queue.rate)
            try checkNativeDispatch(account, cache: cache)
            take.execution.conditioning = try await cache.commit(receipt, path: input.path)
            take.execution.pendingEncoding = nil
            take.execution.encoderJob = job
            take.execution.encoderEndpoint = queue.endpoint
            take.execution.preparedAt = Date()
            take.execution.preparingNativeInput = false
            take.execution.promptID = nil
            take.execution.submittedAt = nil
            return take
        } catch {
            if Task.isCancelled, compute.leaveServerlessRendering { throw error }
            let saved = take
            try await Task { @MainActor in
                if let state = try? await queue.client.status(of: job, on: queue.endpoint),
                   !state.isTerminal { try await self.requestHubStop(saved.id) }
                try await self.reconcileNativePreparation(
                    saved, project: project, sceneID: sceneID, endpoint: queue.endpoint, job: job
                )
            }.value
            throw error
        }
    }

    func recoverNativeEncoder(_ take: TakeRecord, project: ProductionProject, sceneID: String) async throws {
        // The row changes endpoints before the take is saved and before the renderer POST.
        if let row = compute.jobs.records.first(where: { $0.id == take.id }),
           row.state == .preparing, row.remoteID == nil, let job = take.execution.promptID,
           let encoder = take.execution.renderEndpoint,
           gpu.receiptEndpoint(row.externalEndpoint, route: .h3Renderer) != nil {
            try await reconcileNativePreparation(take, project: project, sceneID: sceneID, endpoint: encoder, job: job)
            return
        }
        let (endpoint, job) = try savedHubJob(take)
        try await reconcileNativePreparation(take, project: project, sceneID: sceneID, endpoint: endpoint, job: job)
    }

    /// A reconnect never starts the second paid stage without another review.
    func reconcileNativePreparation(
        _ original: TakeRecord, project: ProductionProject, sceneID: String,
        endpoint: RunPodServerless.Endpoint, job: String
    ) async throws {
        guard let provider = gpu.provider as? RunPodProvider,
              gpu.receiptEndpoint(endpoint.queueURL, route: .h3Encoder) == endpoint else {
            throw StudioError.message("Check the preparation on its original account.")
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: .h3Encoder)
        let expiry = compute.jobs.records.first { $0.id == original.id }?.serverlessExpiry
        let status = try await client.status(of: job, on: endpoint, expiry: expiry)
        guard status.isTerminal else { throw StudioError.message("Preparation is still running. Check Compute.") }
        var take = original
        take.cost.encoderCost = status.executionCost(hourlyRate: take.cost.approvedHourlyRate)
        take.cost.gpuCost = take.cost.encoderCost
        if status.state == .completed, let pending = take.execution.pendingEncoding {
            let queue = NativeH3Queue(client: client, endpoint: endpoint, rate: take.cost.approvedHourlyRate ?? 0)
            if pending.receipt == nil {
                _ = try await queue.uploadReceipt(job) { receipt in
                    take.execution.pendingEncoding?.receipt = receipt
                    try project.saveTake(take, sceneID: sceneID)
                }
            }
            guard let receipt = take.execution.pendingEncoding?.receipt,
                  try await refPackPublisher() == pending.owner,
                  gpu.receiptEndpoint(endpoint.queueURL, route: .h3Encoder) == endpoint,
                  let token = try keyStore.read(gpu.renderTokenKey), !token.isEmpty else {
                throw StudioError.message("Restore the original render and Hugging Face accounts, then check the job.")
            }
            let connection = huggingFace
            let cache = try NativeH3Cache(
                repo: RepoID(pending.owner + "/" + NativeH3Cache.name),
                writer: HubClient(
                    tokenProvider: { try await connection.optionalAccessToken() }, transport: provider.transport
                ),
                reader: HubClient(token: token, transport: provider.transport)
            )
            take.execution.conditioning = try await cache.commit(receipt, path: pending.path)
            take.execution.encoderJob = job
            take.execution.encoderEndpoint = endpoint
            take.execution.preparedAt = Date()
            take.execution.pendingEncoding = nil
            take.execution.preparingNativeInput = false
        }
        take.execution.state = .failed
        let detail = take.execution.conditioning == nil
            ? "Preparation ended before rendering. Review the shot again."
            : "Preparation saved for reuse. No movie was rendered. Review the shot to start rendering."
        take.execution.failure = detail
        try project.saveTake(take, sceneID: sceneID)
        try compute.jobs.update(take.id, state: .failed, detail: detail, executionCost: take.cost.gpuCost)
    }
}

@MainActor
extension NativeH3Queue {
    func uploadReceipt(_ job: String, save: (JSONObject) throws -> Void) async throws -> JSONObject {
        var receipt: JSONObject?
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: job, on: endpoint)
            for item in read.items {
                if let uploaded = item.objectValue?["uploaded"]?.objectValue {
                    guard receipt == nil else { throw StudioError.message("Duplicate preparation receipt.") }
                    let file = JSONObject(uploaded.pairs.filter { ["path", "sha256", "size"].contains($0.key) })
                    try save(file)
                    receipt = file
                }
            }
            switch read.state {
            case .completed:
                if let receipt { return receipt }
                if read.items.isEmpty { throw StudioError.message("No private preparation receipt arrived.") }
            case .failed, .cancelled, .timedOut:
                throw StudioError.message("The preparation worker stopped. Check Compute.")
            default:
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            }
        }
    }
}
