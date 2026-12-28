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

    func renderEndpointKey(_ route: ServerlessRenderRoute, name: String? = nil) -> String {
        "ConceptStudio.render.\(runpodKeyFingerprint).\(name ?? route.rawValue).\(route.revision)"
    }

    func renderEndpoint(_ route: ServerlessRenderRoute) -> RunPodServerless.Endpoint? {
        savedRenderEndpoint(renderEndpointKey(route))
    }

    private func savedRenderEndpoint(_ key: String) -> RunPodServerless.Endpoint? {
        preferences.data(forKey: key).flatMap { try? JSONDecoder().decode(RunPodServerless.Endpoint.self, from: $0) }
    }

    /// Earlier queues remain available only to recover a job saved on this account.
    func receiptEndpoint(_ url: URL?, route: ServerlessRenderRoute? = nil) -> RunPodServerless.Endpoint? {
        guard let url else { return nil }
        for candidate in route.map({ [$0] }) ?? ServerlessRenderRoute.allCases {
            if let current = renderEndpoint(candidate), current.queueURL == url { return current }
            guard let previous = candidate.previousNativeQueue else { continue }
            let previousKey = renderEndpointKey(candidate, name: previous)
            if let saved = savedRenderEndpoint(previousKey), saved.queueURL == url { return saved }
            guard candidate == .h3Encoder || candidate == .h3Renderer else { continue }
            let prior = candidate == .h3Encoder ? "native-h3-encoder-4090" : "native-h3-renderer-5090"
            let key = renderEndpointKey(.nativeH3, name: prior)
            if let saved = savedRenderEndpoint(key), saved.queueURL == url { return saved }
        }
        return nil
    }
}

private extension TakeCost {
    mutating func recordServerlessExecution(_ status: RunPodServerless.Job?) {
        guard let status, status.isTerminal else { return }
        if let delay = status.delayMilliseconds, delay >= 0 { serverlessDelayMS = delay }
        if let execution = status.executionMilliseconds, execution >= 0 { serverlessExecutionMS = execution }
        guard let cost = status.executionCost(hourlyRate: approvedHourlyRate) else { return }
        gpuCost = cost + (encoderCost ?? 0)
        basis = "Estimated from RunPod execution time. Excludes startup and idle charges."
    }
}

struct StoppedRender: LocalizedError {
    let status: RunPodServerless.JobState
    var errorDescription: String? {
        "Serverless job \(status.rawValue)."
    }
}

extension StudioSession {
    func requireServerlessComputeReady() throws -> RunPodProvider {
        guard !demoMode else {
            throw StudioError.message("Close the demo project before rendering on RunPod Serverless.")
        }
        guard let provider = gpu.provider as? RunPodProvider else {
            throw StudioError.message("Add your RunPod API key in Settings to render on RunPod Serverless.")
        }
        guard !compute.jobs.records.contains(where: {
            $0.isServerlessRender && $0.state == .retained && $0.awaitsAutomaticCollection
        }) else {
            throw StudioError.message("Collect the finished take in Compute before starting another render.")
        }
        guard !compute.jobs.records.contains(where: {
            ($0.state == .waiting && $0.kind == .render) || ($0.state.occupiesGPU && !$0.runsBesideServerless)
        }) else {
            throw StudioError.message("Finish the waiting jobs in Compute first.")
        }
        return provider
    }

    struct HubRenderAccess {
        let account: String
        let route: ServerlessRenderRoute
        let publication: RefPackPublishing.Review?
    }

    /// Checks RunPod readiness, Hugging Face read-token permissions, and local RefPack upload
    /// eligibility before freezing a take or calling prompt writers.
    @discardableResult func preflightHubRender(
        for route: ServerlessRenderRoute,
        hasPendingRefPacks: Bool,
        publication: RefPackPublishing.Review? = nil,
        repositories: String,
        token: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws -> HubRenderAccess {
        _ = try route.image()
        _ = try requireServerlessComputeReady()
        let account = gpu.runpodKeyFingerprint
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw StudioError.message("Paste a Hugging Face read token first.")
        }
        if FilmSetup.needsPublisher(localPacks: hasPendingRefPacks, repositories: repositories),
           try await huggingFace.loadPublishingProfile() == nil {
            throw StudioError.message(
                "Sign in to Hugging Face in Settings so local RefPacks can upload to your private "
                    + "\(RefPackPublishing.repoName) dataset, or enter a Hub repo that already holds them."
            )
        }
        guard !demoMode else { throw CancellationError() }
        try requireServerlessAccount(account)
        message = "Checking Hugging Face access…"
        try await RenderHub(token: trimmed, transport: hubTransport).checkAccess(route)
        try requireServerlessAccount(account)
        return HubRenderAccess(account: account, route: route, publication: publication)
    }

    func requireServerlessAccount(_ account: String) throws {
        guard gpu.runpodKeyFingerprint == account else {
            throw StudioError.message("The RunPod account changed. Review the operation again.")
        }
    }

    func storeRenderToken(_ token: String, provider: RunPodProvider) async throws {
        try keyStore.save(token, account: gpu.renderTokenKey)
        try await provider.storeSecret(name: H3VideoVariant.secret, value: token)
    }

    func submitHubRender(
        _ original: TakeRecord, project: ProductionProject, sceneID: String, repositories: String, token: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30),
        verifiedAccess: HubRenderAccess? = nil, post: ServerlessPost.Approval? = nil,
        ltxImage: String? = ServerlessRenderRoute.ltxImage
    ) async throws {
        if let verifiedAccess { try requireServerlessAccount(verifiedAccess.account) }
        let route = try original.serverlessVariant
        if let verifiedAccess, verifiedAccess.route != route {
            throw StudioError.message("The render worker changed. Review the cost again.")
        }
        let image = try route.image(ltxImage: ltxImage)
        if route == .ltx25 {
            guard post != nil || (original.operationTitle == nil && !original.ltxLocalInputs.contains {
                $0.role == "adapter"
            }) else { throw StudioError.message("Review the LTX inputs and price before sending this take.") }
            try original.checkLTXRecipe(in: project.directory)
        } else {
            try H3CockpitGraph.checkStockSampling(in: original.request.graph)
        }
        let jobs = compute.jobs
        let provider = try requireServerlessComputeReady()
        let trimmedToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedToken.isEmpty else {
            throw StudioError.message("Paste a Hugging Face read token first.")
        }
        var take = original
        let runpod = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let account = gpu.runpodKeyFingerprint
        let hub = RenderHub(token: trimmedToken, transport: hubTransport)
        if verifiedAccess?.route != route {
            message = "Checking Hugging Face access and frozen files…"
            try await hub.checkAccess(route)
        }
        let rate = try await runpod.renderRate()
        try requireServerlessAccount(account)
        let payload = try await serverlessPayload(
            for: &take, project: project, sceneID: sceneID, hub: hub, repositories: repositories,
            post: post, access: verifiedAccess ?? .init(account: account, route: route, publication: nil),
            rate: rate
        )
        _ = try runpod.submission(payload)
        try Task.checkCancellation()
        // Both the saved token and the remembered queue are scoped to the current account.
        try requireServerlessAccount(account)
        try await storeRenderToken(trimmedToken, provider: provider)
        try requireServerlessAccount(account)
        message = "Preparing the \(route.rawValue.uppercased()) queue…"
        let endpoint = try await runpod.ensureEndpoint(gpu.renderEndpoint(route), image: image)
        try requireServerlessAccount(account)
        try gpu.preferences.set(JSONEncoder().encode(endpoint), forKey: gpu.renderEndpointKey(route))
        try await runpod.verifyRenderEndpoint(endpoint, route: route, ltxImage: ltxImage)
        try Task.checkCancellation()
        take.execution.renderEndpoint = endpoint
        take.execution.server = endpoint.queueURL
        take.execution.modelRevisions = route == .ltx25 ? take.ltxModelRevisions : [route.repo: route.revision]
        take.execution.imageDigest = endpoint.image.components(separatedBy: "@").last
        take.cost.approvedHourlyRate = rate
        take.cost.basis = "Serverless execution rate. Startup and idle time are charged separately."
        guard gpu.runpodKeyFingerprint == account,
              jobs.permitsDispatch(nil, endpoint.queueURL) else {
            throw StudioError.message("The Compute account, rental or queue changed during preparation.")
        }
        if let post {
            try post.verify(
                original, owner: huggingFace.username, account: account,
                rate: rate, project: project, sceneID: sceneID
            )
        }
        let submitted = try await startHubJob(
            take,
            project: project,
            sceneID: sceneID,
            runpod: runpod,
            endpoint: endpoint,
            payload: payload
        )
        try await followHubRender(submitted, project: project, sceneID: sceneID)
    }

    func startHubJob(
        _ prepared: TakeRecord, project: ProductionProject, sceneID: String, runpod: RunPodServerless,
        endpoint: RunPodServerless.Endpoint, payload: JSONObject, preparingAfter previous: UUID? = nil
    ) async throws -> TakeRecord {
        var take = prepared
        let jobs = compute.jobs
        if take.execution.encoderJob == nil {
            try jobs.enqueueTakes([take], sceneID: sceneID, in: project, budget: nil)
        }
        do {
            if let encoder = take.execution.encoderJob {
                try jobs.advanceToRenderer(take.id, encoderJob: encoder, endpoint: endpoint.queueURL)
            } else {
                try jobs.dispatch(
                    take.id,
                    podID: nil,
                    external: endpoint.queueURL,
                    ceiling: nil,
                    spend: nil,
                    preparingAfter: previous
                )
            }
            take.execution.state = .unknown
            take.execution.submittedAt = Date()
            try project.saveTake(take, sceneID: sceneID)
            let transportWait = (runpod.transport as? URLSessionTransport)?.timeout ?? 600
            try jobs.beginServerlessSubmission(take.id, lifetime: transportWait + runpod.lifetime)
            // Once POST begins, receive and persist its ID even if the user closes the sheet.
            let job = try await Task { try await runpod.submit(payload, to: endpoint) }.value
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
                if let row = jobs.records.first(where: { $0.id == take.id }), row.state == .waiting {
                    try jobs.cancelWaiting(take.id)
                } else if let row = jobs.records.first(where: { $0.id == take.id }),
                          row.state == .preparing, row.remoteID == nil {
                    let detail = take.execution.encoderJob != nil
                        ? "Preparation ended before rendering. Review the shot again."
                        : "Interrupted before submitting the take."
                    if take.cost.gpuCost == nil, let encoderCost = take.cost.encoderCost {
                        take.cost.gpuCost = encoderCost
                    }
                    take.execution.state = .failed
                    take.execution.failure = detail
                    try? project.saveTake(take, sceneID: sceneID)
                    try? jobs.update(take.id, state: .failed, detail: detail, executionCost: take.cost.gpuCost)
                }
            }
            throw error
        }
        return take
    }

    func serverlessPayload(
        for take: inout TakeRecord, project: ProductionProject, sceneID: String, hub: RenderHub,
        repositories: String, post: ServerlessPost.Approval?, access: HubRenderAccess, rate: Double
    ) async throws -> JSONObject {
        let payload: JSONObject
        if let post {
            try project.requireWritableScene(sceneID)
            try post.verify(
                take,
                owner: huggingFace.username,
                account: access.account,
                rate: rate,
                project: project,
                sceneID: sceneID
            )
            let pins = try await post.plan.pin(hub: hub, client: hubClient)
            if access.route == .ltx25 {
                let input = try take.ltxPayload(in: project.directory, pins: pins)
                payload = try await take.pinLTXIdentity(input, hub: hub, pins: pins)
            } else {
                payload = try take.prepareHubPost(post.plan, pins: pins)
            }
            take.cost.serverlessQuote = post.price
        } else if access.route == .ltx25 {
            let input = try take.ltxPayload(in: project.directory)
            payload = try await take.pinLTXIdentity(input, hub: hub)
        } else {
            if take.reveal != nil {
                guard let price = take.cost.serverlessQuote, price.account == access.account,
                      price.hourlyRate == rate, price.seconds == access.route.timeout else {
                    throw StudioError.message("Review the reveal and the current Serverless price again.")
                }
            } else if take.operationTitle != nil {
                throw StudioError.message("Review this operation before sending it.")
            }
            let repos = repositories.split(whereSeparator: { $0.isWhitespace || $0 == "," }).map(String.init)
            var pins = try await hub.pin(&take, in: project, repositories: repos, allowLocalAdapters: true) {
                try await publishRefPacks($0, approved: access.publication)
            }
            if !access.route.isNative {
                take.request.graph = try take.request.draft(forGPU: "NVIDIA RTX PRO 6000 Blackwell Server Edition")
                    .nodes
            }
            let transfers = try await stageLocalTakeFiles(
                take, directory: project.directory, pins: pins, hub: hub, account: access.account
            )
            for digest in take.requiredHubDigests where pins[digest] == nil {
                pins[digest] = transfers[digest]
            }
            payload = try take.prepareHubTake(files: pins, directory: project.directory, transfers: transfers)
        }
        return payload
    }

    /// The persisted account endpoint and remote ID both have to match. A request is not confirmation.
    func requestHubStop(_ id: UUID) async throws {
        guard let row = compute.jobs.records.first(where: { $0.id == id }),
              row.canRequestHubStop, let job = row.remoteID, let provider = gpu.provider as? RunPodProvider,
              let endpoint = gpu.receiptEndpoint(row.externalEndpoint) else {
            throw StudioError.message("Check the original RunPod account and wait for the queued job ID.")
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport)
        if case .fittingExamPair = row.request { compute.jobs.nativeStops.insert(id) }
        let stoppingRenderer = gpu.receiptEndpoint(endpoint.queueURL, route: .h3Renderer) != nil
        if stoppingRenderer || gpu.receiptEndpoint(endpoint.queueURL, route: .h3Encoder) != nil {
            compute.jobs.nativeStops.insert(id)
        }
        if try await client.cancel(job, on: endpoint),
           let current = compute.jobs.records.first(where: { $0.id == id }),
           current.remoteID == job, current.externalEndpoint == endpoint.queueURL {
            try compute.jobs.confirmStopRequest(id)
        }
        if stoppingRenderer {
            await cancelOverlappingNativeEncoders(for: row, client: client)
        }
        if !busy, !compute.stoppingAll,
           let current = compute.jobs.records.first(where: { $0.id == id }) { checkComputeJob(current) }
    }

    private func cancelOverlappingNativeEncoders(for rendererRow: ComputeJob, client: RunPodServerless) async {
        let overlapping = compute.jobs.records.filter { other in
            other.id != rendererRow.id && other.canRequestHubStop && other.originPath == rendererRow.originPath
                && gpu.receiptEndpoint(other.externalEndpoint, route: .h3Encoder) != nil
        }
        for other in overlapping {
            guard let job = other.remoteID,
                  let endpoint = gpu.receiptEndpoint(other.externalEndpoint, route: .h3Encoder) else { continue }
            compute.jobs.nativeStops.insert(other.id)
            if await (try? client.cancel(job, on: endpoint)) == true,
               let current = compute.jobs.records.first(where: { $0.id == other.id }),
               current.remoteID == job, current.externalEndpoint == endpoint.queueURL {
                try? compute.jobs.confirmStopRequest(other.id)
            }
        }
    }

    /// A running local task owns the POST until it has saved the result. On relaunch only the receipts remain.
    func stopServerlessWork() async {
        guard !demoMode, compute.hasServerlessWork else { return }
        let interrupted = compute.interruptedBuild
        if let task {
            task.cancel()
            await task.value
        }
        if let interrupted {
            do { try await checkInterruptedBuild(interrupted, stop: true) } catch { errorMessage = Self.describe(error)
            }
        }
        if let warning = compute.unconfirmedBuildStop { errorMessage = warning }
        for row in compute.jobs.records where row.isServerlessRender && row.state.occupiesGPU {
            do { try await stopSavedServerlessRender(row) } catch { errorMessage = Self.describe(error) }
        }
    }

    private func stopSavedServerlessRender(_ row: ComputeJob) async throws {
        if case .fittingExamPair = row.request, let bookmark = row.bookmark {
            let origin = try compute.jobs.resolveBookmark(bookmark)
            let scoped = origin.startAccessingSecurityScopedResource()
            defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
            try await recoverFittingExamPair(row, in: origin, stop: true)
            return
        }
        guard let bookmark = row.bookmark, let request = row.request, let sceneID = request.productionScene
        else { throw StudioError.message("Open the original project to check the serverless job.") }
        let origin = try compute.jobs.resolveBookmark(bookmark)
        let scoped = origin.startAccessingSecurityScopedResource()
        defer { if scoped { origin.stopAccessingSecurityScopedResource() } }
        let project = try ProductionProject.open(at: origin)
        var take = try request.productionAttempt(row.id, in: project)
        if [.done, .failed, .retained].contains(take.execution.state) {
            try compute.jobs.update(row.id, state: take.execution.state, executionCost: take.cost.gpuCost)
            return
        }
        if take.execution.promptID == nil || take.execution.preparingNativeInput == true && row.state == .preparing {
            try await followHubRender(take, project: project, sceneID: sceneID)
            return
        }
        let (endpoint, job) = try savedHubJob(take)
        guard let provider = gpu.provider as? RunPodProvider,
              try gpu.receiptEndpoint(endpoint.queueURL, route: take.serverlessVariant) != nil else {
            throw StudioError.message("Check the serverless job on its original RunPod account.")
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport)
        if row.stopRequested != true, try await client.cancel(job, on: endpoint) {
            try compute.jobs.confirmStopRequest(row.id)
        }
        if take.execution.preparingNativeInput == true {
            try await reconcileNativePreparation(take, project: project, sceneID: sceneID, endpoint: endpoint, job: job)
            return
        }
        let status = try await client.status(of: job, on: endpoint, expiry: row.serverlessExpiry)
        switch status.state {
        case .completed:
            take.execution.state = .retained
            take.execution.failure = "Finished before the stop. Collect the result in Compute promptly."
        case .cancelled, .failed, .timedOut:
            take.execution.state = .failed
            take.execution.failure = status.error ?? StoppedRender(status: status.state).localizedDescription
        case .running, .queued, .unknown:
            throw StudioError.message("Stop requested. Check Compute for confirmation. RunPod may still be billing.")
        }
        take.cost.recordServerlessExecution(status)
        try project.saveTake(take, sceneID: sceneID)
        try compute.jobs.update(
            row.id, state: take.execution.state, detail: take.execution.failure ?? "", executionCost: take.cost.gpuCost
        )
    }

    /// The take receipt is saved first. Recover its acknowledged ID if the app quit between saves.
    func savedHubJob(_ take: TakeRecord) throws -> (RunPodServerless.Endpoint, String) {
        guard let endpoint = take.execution.renderEndpoint, let job = take.execution.promptID,
              let row = compute.jobs.records.first(where: { $0.id == take.id }),
              row.externalEndpoint == endpoint.queueURL, take.execution.server == endpoint.queueURL,
              !job.isEmpty, row.remoteID == job || (row.remoteID == nil && row.state == .unknown) else {
            throw StudioError.message("Check this submission on the original RunPod account before trying again.")
        }
        if row.remoteID == nil {
            try compute.jobs.update(row.id, state: .submitted, remoteID: job, detail: "Reconnected to the saved job.")
        }
        return (endpoint, job)
    }

    private func settleMissingID(_ original: TakeRecord, project: ProductionProject, sceneID: String) throws -> Bool {
        var take = original
        if take.execution.promptID == nil, let row = compute.jobs.records.first(where: { $0.id == take.id }),
           row.isServerlessRender, row.remoteID == nil, row.externalEndpoint == take.execution.renderEndpoint?.queueURL,
           row.externalEndpoint == take.execution.server {
            // The row is armed after the take is saved and before POST. A crash before arming never submitted.
            let unsubmitted = row.state == .preparing
            guard unsubmitted || (row.state == .unknown && row.serverlessExpiry.map { $0 <= Date() } == true) else {
                throw StudioError.message("No job ID received. Check RunPod before retrying. This take may be billing.")
            }
            let detail = unsubmitted ? "Interrupted before submitting the take."
                : "The submission expired without a job ID. RunPod may have billed one run."
            if take.cost.gpuCost == nil, let encoderCost = take.cost.encoderCost {
                take.cost.gpuCost = encoderCost
            }
            take.execution.state = .failed
            take.execution.failure = detail
            try project.saveTake(take, sceneID: sceneID)
            try compute.jobs.update(take.id, state: .failed, detail: detail, executionCost: take.cost.gpuCost)
            return true
        }
        return false
    }

    private func collectionClient(
        _ take: TakeRecord, pages: ServerlessMovie, endpoint: RunPodServerless.Endpoint
    ) throws -> RunPodServerless? {
        if pages.drained { return nil }
        let route = try take.serverlessVariant
        guard let provider = gpu.provider as? RunPodProvider,
              gpu.receiptEndpoint(endpoint.queueURL, route: route) != nil else {
            throw StudioError.message("Check this submission on the original RunPod account before trying again.")
        }
        return RunPodServerless(key: provider.key, transport: provider.transport, render: route)
    }

    func followHubRender(
        _ original: TakeRecord, project: ProductionProject, sceneID: String,
        saveEncoding: ((JSONObject) async throws -> Void)? = nil
    ) async throws {
        var take = original
        if try settleMissingID(take, project: project, sceneID: sceneID) { return }
        if take.execution.preparingNativeInput == true {
            try await recoverNativeEncoder(take, project: project, sceneID: sceneID)
            return
        }
        let (endpoint, job) = try savedHubJob(take)
        let output = try project.attemptFolder(take, sceneID: sceneID).appendingPathComponent("outputs")
        var pages = try ServerlessMovie(output: output)
        try await pages.recoverManifest(
            for: take.serverlessFileExtension, retainLatent: take.execution.retainLatent == true
        )
        let client = try collectionClient(take, pages: pages, endpoint: endpoint)
        var delivered = false
        do {
            if let client {
                pages = try await collectServerlessMovie(
                    client, job: job, endpoint: endpoint, takeID: original.id, output: output
                )
            }
            let collected = try await pages.collect(original, in: project, output: output)
            take.outputs = collected.outputs
            take.execution.workerTiming = collected.timing
            if let warning = collected.warning { take.execution.warning = warning }
            if let saveEncoding {
                do {
                    guard let receipt = pages.uploaded else { throw CancellationError() }
                    try await saveEncoding(receipt)
                } catch {
                    take.execution.warning = "The movie is saved. The next take will need fresh preparation."
                }
            }
            let status = try? await client?.status(of: job, on: endpoint)
            take.cost.recordServerlessExecution(status)
            take.execution.failure = nil
            take.execution.state = .done
            take.execution.deliveredAt = Date()
            take.execution.observedCompletionAt = Date()
            try project.saveTake(take, sceneID: sceneID)
            delivered = true
            message = project.savedTakeNotice(take, sceneID: sceneID, otherwise: "Serverless take saved.")
            if let warning = take.execution.warning { message += " " + warning }
            try compute.jobs.update(take.id, state: .done, detail: message, executionCost: take.cost.gpuCost)
            try? FileManager.default.removeItem(at: output.appendingPathComponent(".stream"))
        } catch {
            if delivered { throw error }
            if Task.isCancelled, !compute.leaveServerlessRendering,
               compute.jobs.records.first(where: { $0.id == original.id })?.canRequestHubStop == true {
                do {
                    try await Task { @MainActor in try await self.requestHubStop(original.id) }.value
                } catch { errorMessage = "RunPod did not confirm the stop. Check Compute. " + Self.describe(error) }
            }
            take.outputs = []
            take.execution.deliveredAt = nil
            let expiry = compute.jobs.records.first { $0.id == original.id }?.serverlessExpiry
            let state = await Task { @MainActor in
                try? await client?.status(of: job, on: endpoint, expiry: expiry)
            }.value
            take.cost.recordServerlessExecution(state)
            if pages.drained || (state?.state == .completed && !(error is StoppedRender)) {
                // Verification failures are final. A transport or disk interruption can still
                // collect the same job, without reserving the GPU or paying for a replacement.
                let retryable = !pages.drained || error is CocoaError || error is CancellationError
                take.execution.state = retryable ? .retained : .failed
                take.execution.failure = error.localizedDescription
            } else {
                let terminal = error is StoppedRender || state
                    .map { [.cancelled, .timedOut, .failed].contains($0.state) } == true
                take.execution.state = terminal ? .failed : .unknown
                take.execution.failure = state?
                    .error ?? (terminal ? error.localizedDescription : "Check the job in Compute.")
            }
            if [.retained, .unknown].contains(take.execution.state) {
                compute.lostRenderConnection = Self.describe(error)
            }
            try project.saveTake(take, sceneID: sceneID)
            try compute.jobs.update(
                take.id, state: take.execution.state, detail: take.execution.failure ?? "",
                executionCost: take.cost.gpuCost
            )
            throw error
        }
    }

    /// Stream reads consume items. Save each page locally so reconnecting never resubmits a paid job.
    func collectServerlessMovie(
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
            case .queued, .running, .unknown:
                if read.state == .unknown {
                    message = "Waiting for RunPod to confirm the job status…"
                } else if pages.collecting {
                    message = "Receiving the movie…"
                } else if read.state == .queued {
                    message = "Waiting for the \(client.render?.title ?? "render") worker…"
                } else {
                    message = pages.stage == "staging" ? "Verifying Hub inputs…" : "Rendering on RunPod…"
                }
                let state: ComputeJob.State = if read.state == .unknown {
                    .unknown
                } else {
                    pages.collecting ? .collecting : .running
                }
                try compute.jobs.update(takeID, state: state, detail: message)
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                throw StoppedRender(status: read.state)
            }
        }
    }
}
