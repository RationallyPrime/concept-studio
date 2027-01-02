import ConceptCore
import Foundation

extension StudioSession {
    struct CockpitReview {
        let request: CockpitServerlessRequest
        let price: ServerlessPost.Price
        let destination: RepoID?

        @MainActor func verify(_ run: H3CockpitRun, owner: String?, account: String, rate: Double) throws {
            guard run.usesCockpitQueue, run.renderBudget.isFinite, run.renderBudget >= price.maximumExecutionCost,
                  rate == price.hourlyRate, account == price.account, price.seconds == Self.limit(
                      run.renderBudget,
                      rate: rate
                  ),
                  destination == nil || destination?.namespace == owner,
                  try run.readReceipt()?.isPending != true, try run.cockpitRequest() == request else {
                throw StudioError.message("Review this Cockpit run, its files, accounts and execution price again.")
            }
        }

        /// Studio cannot tell how long a custom graph takes, so the job may run until its budget is spent.
        static func limit(_ budget: Double, rate: Double) -> TimeInterval {
            guard budget.isFinite, rate > 0 else { return H3VideoVariant.timeout }
            let seconds = (budget / rate * 3600).rounded(.down)
            return min(H3VideoVariant.longestRender, max(H3VideoVariant.timeout, seconds))
        }
    }

    func reviewCockpit(_ run: H3CockpitRun) async throws -> CockpitReview {
        let request = try run.cockpitRequest()
        _ = try request.route.image()
        let account = gpu.runpodKeyFingerprint
        let provider = try requireServerlessComputeReady()
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: request.route)
        var destination: RepoID?
        if request.files.contains(where: \.upload) {
            guard let owner = try await huggingFace.loadPublishingProfile(), !owner.isEmpty else {
                throw StudioError.message("Sign in to Hugging Face in Settings to stage large inputs privately.")
            }
            destination = try RepoID(owner + "/conceptstudio-takes")
        }
        let rate = try await client.renderRate()
        let price = ServerlessPost.Price(
            hourlyRate: rate, seconds: CockpitReview.limit(run.renderBudget, rate: rate), account: account
        )
        try requireServerlessAccount(account)
        return CockpitReview(request: request, price: price, destination: destination)
    }

    func submitCockpit(
        _ run: H3CockpitRun, review: CockpitReview, token: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws {
        let request = review.request
        let route = request.route
        let account = review.price.account
        let image = try route.image()
        let provider = try requireServerlessComputeReady()
        try requireServerlessAccount(account)
        try await gpu.requireLicence(for: route)
        let hub = try await renderHub(token: token, transport: hubTransport)
            .access(to: route, privateInputs: review.destination != nil)
        var client = RunPodServerless(
            key: provider.key, transport: provider.transport, render: route, readsHub: !hub.token.isEmpty
        )
        client.jobLimit = review.price.seconds
        let rate = try await client.renderRate()
        func verify() throws {
            try Task.checkCancellation()
            guard cockpit === run else { throw CancellationError() }
            try review.verify(run, owner: huggingFace.username, account: gpu.runpodKeyFingerprint, rate: rate)
        }
        try verify()
        var pins: [String: RenderHubFile] = [:]
        if let destination = review.destination {
            message = "Staging the approved Cockpit files…"
            let uploads = request.files.filter(\.upload).map(\.source)
            let origins = try await RefPackPublishing.publishFiles(
                uploads, repo: destination, client: hubClient(), message: "Stage approved Cockpit files"
            )
            pins = try await hub.resolve(Set(uploads.map(\.sha256)), repositories: [], origins: origins)
        }
        let payload = try request.payload(pins: pins)
        _ = try client.submission(payload)
        try requireServerlessAccount(account)
        try await storeRenderToken(hub.token, provider: provider)
        try requireServerlessAccount(account)
        message = "Preparing the Cockpit queue…"
        let endpoint = try await gpu.readyQueue(client, key: gpu.renderEndpointKey(route), image: image)
        defer { gpu.releaseQueue(endpoint) }
        try await client.verifyRenderEndpoint(endpoint, route: route)
        await H3CockpitCompletion.prepareNotifications(enabled: request.notify)
        try verify()
        _ = try requireServerlessComputeReady()
        let (input, linksExpire) = try await client.linked(payload, hub: hub, on: endpoint, watched: true)
        try verify()
        try await startCockpit(
            run, request: request, endpoint: endpoint, payload: input, client: client, rate: rate,
            linksExpire: linksExpire
        )
    }

    private func startCockpit(
        _ run: H3CockpitRun, request: CockpitServerlessRequest, endpoint: RunPodServerless.Endpoint,
        payload: JSONObject, client: RunPodServerless, rate: Double, linksExpire: Date?
    ) async throws {
        let jobs = compute.jobs
        var row = ComputeJob(kind: .render, origin: run.project)
        row.request = .render(
            graph: JSONValue.object(request.graph).pythonDumpsData(),
            stage: request.stage,
            external: nil
        )
        row.budget = run.renderBudget
        row.detail = request.stage.title
        var receipt = CockpitReceipt.attempt(
            row.id, at: endpoint.queueURL, stage: request.stage, prompt: request.graph, lease: nil
        )
        receipt.queue = endpoint
        receipt.stateKey = request.stateKey
        receipt.priorState = request.files.first { $0.name == "run" }?.source.sha256
        receipt.executionRate = rate
        receipt.notify = request.notify
        receipt.chime = request.chime
        receipt.imageDigest = endpoint.image.components(separatedBy: "@").last
        try jobs.enqueue(row, in: run.project)
        do {
            try jobs.dispatch(row.id, podID: nil, external: endpoint.queueURL, ceiling: row.budget, spend: nil)
            try run.save(receipt)
            run.receipt = receipt
            let wait = (client.transport as? URLSessionTransport)?.timeout ?? 600
            try jobs.beginServerlessSubmission(row.id, lifetime: wait + client.lifetime, linksExpire: linksExpire)
        } catch {
            try jobs.update(row.id, state: .failed, detail: error.localizedDescription)
            if run.pendingTakeID == row.id { try run.removeReceipt() }
            throw error
        }
        run.status = "Waiting for RunPod to acknowledge this Cockpit job."
        run.problem = ""
        do {
            let remote = try await Task { try await client.submit(payload, to: endpoint) }.value
            _ = try run.rememberSubmission(CockpitSubmission(id: remote, warning: nil), for: receipt)
        } catch let error as RunPodServerless.SubmissionRejected {
            try jobs.update(row.id, state: .failed, detail: error.localizedDescription)
            if run.pendingTakeID == row.id { try run.removeReceipt() }
            run.status = ""
            throw error
        } catch {
            run.status = "Check the original job in Compute. RunPod may have accepted the request."
            throw error
        }
        guard let queued = jobs.records.first(where: { $0.id == row.id }) else { throw CancellationError() }
        try await recoverCockpit(queued, in: run.project)
    }

    /// Read the existing ticket only. A lost acknowledgement is never permission to repeat the POST.
    func recoverCockpit(_ row: ComputeJob, in origin: URL, stop: Bool = false) async throws {
        let run: H3CockpitRun = if let cockpit, cockpit.project.standardizedFileURL == origin.standardizedFileURL {
            cockpit
        } else {
            H3CockpitRun(project: origin, preferences: preferences)
        }
        let jobs = compute.jobs
        if row.state == .preparing, row.remoteID == nil {
            if let saved = try run.readReceipt(), saved.takeID == row.id, saved.promptID == nil {
                try run.removeReceipt()
            }
            try jobs.update(row.id, state: .failed, detail: "Interrupted before submitting the Cockpit run.")
            return
        }
        guard row.isServerlessCockpit, case let .render(data, stage, nil, _) = row.request,
              let graph = try JSONValue(parsing: data).objectValue,
              let number = H3CockpitGraph.Draft(graph).input("15", "run_number")?.intValue,
              let receipt = try run.readReceipt(), receipt.takeID == row.id, receipt.stage == stage,
              let key = receipt.stateKey, let endpoint = receipt.queue, endpoint.queueURL == row.externalEndpoint,
              receipt.server == endpoint.queueURL else {
            throw StudioError.message("Restore the original Cockpit project and queue receipt.")
        }
        run.receipt = receipt
        if !receipt.isPending {
            try jobs.update(row.id, state: receipt.partial == true ? .failed : .done, detail: receipt.summary ?? "")
            return
        }

        guard let remote = receipt.promptID, !remote.isEmpty else {
            guard row.remoteID == nil, row.state == .unknown, row.serverlessExpiry.map({ $0 <= Date() }) == true else {
                throw StudioError.message("No job ID yet. Check RunPod before retrying. This job may be billing.")
            }
            let detail = "The request expired without an ID. RunPod may have billed one job."
            try finishCockpit(row, run: run, receipt: receipt, detail: detail, failed: true, status: nil)
            return
        }
        guard row.remoteID == remote || (row.remoteID == nil && row.state == .unknown),
              let folder = ReferenceAssetPaths.confinedURL(
                  relativePath: ".conceptstudio/cockpit/requests/" + row.id.uuidString, in: origin,
                  requireExisting: false
              ) else { throw StudioError.message("Restore this job’s original RunPod receipt and project folder.") }
        if row.remoteID == nil {
            try jobs.update(row.id, state: .submitted, remoteID: remote, detail: "Reconnected to RunPod.")
        }
        let pending = PendingCockpit(
            row: row,
            run: run,
            receipt: receipt,
            stage: stage,
            key: key,
            number: number,
            endpoint: endpoint,
            remote: remote,
            folder: folder
        )
        let pages = try ServerlessMovie(output: folder)
        try await pages.recoverCockpitManifest()
        var client: RunPodServerless?
        if !pages.drained {
            let variant = try stage == .assembleOnly ? H3VideoVariant.fl2va : H3VideoVariant(graph: graph)
            let route = ServerlessRenderRoute.cockpit(variant)
            guard let provider = gpu.provider as? RunPodProvider,
                  gpu.receiptEndpoint(row.externalEndpoint, route: route)?.queueURL == endpoint.queueURL else {
                throw StudioError.message("Check this job on the original RunPod account and Cockpit queue.")
            }
            let api = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
            if stop { try await stopCockpit(pending, api: api); return }
            client = api
        }
        try await collectCockpit(pending, saved: pages, client: client)
    }

    private struct PendingCockpit {
        let row: ComputeJob
        let run: H3CockpitRun
        let receipt: CockpitReceipt
        let stage: H3CockpitGraph.Stage
        let key: String
        let number: Int
        let endpoint: RunPodServerless.Endpoint
        let remote: String
        let folder: URL
    }

    private func finishCockpit(
        _ row: ComputeJob, run: H3CockpitRun, receipt saved: CockpitReceipt,
        detail: String, failed: Bool, status: RunPodServerless.Job?
    ) throws {
        guard try run.readReceipt()?.takeID == row.id else { throw CancellationError() }
        var receipt = saved
        receipt.partial = failed
        receipt.summary = detail
        receipt.outputExtensions = receipt.outputExtensions ?? []
        try run.save(receipt)
        run.receipt = receipt
        run.status = failed ? "" : detail
        run.problem = failed ? detail : ""
        try compute.jobs.update(
            row.id, state: failed ? .failed : .done, detail: detail,
            executionCost: status?.executionCost(hourlyRate: receipt.executionRate) ?? row.cost
        )
        receipt.recordEnd(failed ? .failed : .succeeded)
    }

    private func stopCockpit(_ ticket: PendingCockpit, api: RunPodServerless) async throws {
        let row = ticket.row
        if row.stopRequested != true, try await api.cancel(ticket.remote, on: ticket.endpoint) {
            try compute.jobs.confirmStopRequest(row.id)
        }
        let status = try await api.status(of: ticket.remote, on: ticket.endpoint, expiry: row.serverlessExpiry)
        guard status.isTerminal else {
            throw StudioError.message("Waiting for RunPod to confirm the stop. The job may still be billing.")
        }
        if status.state == .completed {
            try compute.jobs.update(
                row.id, state: .retained, detail: "Job finished. Collect it in Compute.",
                executionCost: status.executionCost(hourlyRate: ticket.receipt.executionRate)
            )
        } else {
            try finishCockpit(
                row,
                run: ticket.run,
                receipt: ticket.receipt,
                detail: StoppedRender(status: status.state).localizedDescription,
                failed: true,
                status: status
            )
        }
    }

    private func collectCockpit(
        _ ticket: PendingCockpit, saved: ServerlessMovie, client: RunPodServerless?
    ) async throws {
        let run = ticket.run
        let origin = run.project
        let row = ticket.row
        let stage = ticket.stage
        let endpoint = ticket.endpoint
        let remote = ticket.remote
        let jobs = compute.jobs
        var receipt = ticket.receipt
        var pages = saved
        run.status = "Receiving the Cockpit result…"
        do {
            if let client {
                pages = try await collectServerlessMovie(
                    client, job: remote, endpoint: endpoint, takeID: row.id, output: ticket.folder
                )
            }
            let received = pages
            let validating = receipt.validating == true
            let prior = receipt.priorState
            let result = try await Task.detached(priority: .userInitiated) {
                try received.saveCockpitFiles(
                    in: origin,
                    id: row.id,
                    key: ticket.key,
                    number: ticket.number,
                    validating: validating,
                    assembles: stage.assembles,
                    prior: prior
                )
            }.value
            let status = try? await client?.status(of: remote, on: endpoint)
            receipt.outputExtensions = result.extensions
            let label = validating ? "Validation complete." : "Saved the Cockpit run."
            try finishCockpit(
                row,
                run: run,
                receipt: receipt,
                detail: result.report.isEmpty ? label : result.report,
                failed: result.partial,
                status: status
            )
            if !result.partial { run.status = label }
            if !validating, stage.generates, run.value(forID: "runNumberBehavior") == .string("fixed"),
               let field = run.field("15.run_number") {
                run.setValue(.int(result.number), for: field)
            }
            try? FileManager.default.removeItem(at: pages.folder)
            await H3CockpitCompletion.announce(notifications: receipt.notify == true, sound: receipt.chime == true)
        } catch {
            if !receipt.isPending { throw error }
            if Task.isCancelled, !compute.leaveServerlessRendering,
               jobs.records.first(where: { $0.id == row.id })?.canRequestHubStop == true {
                try? await Task { try await self.requestHubStop(row.id) }.value
            }
            let status = await Task { try? await client?.status(of: remote, on: endpoint, expiry: row.serverlessExpiry)
            }.value
            let invalid = pages.drained && !(error is CocoaError || error is CancellationError)
            if invalid || error is StoppedRender || (status?.isTerminal == true && status?.state != .completed) {
                try finishCockpit(
                    row,
                    run: run,
                    receipt: receipt,
                    detail: status?.error ?? error.localizedDescription,
                    failed: true,
                    status: status
                )
            } else {
                let state: ComputeJob.State = pages.drained || status?.state == .completed ? .retained : .unknown
                run.status = "Collect the saved Cockpit job in Compute."
                try jobs.update(
                    row.id,
                    state: state,
                    detail: run.status,
                    executionCost: status?.executionCost(hourlyRate: receipt.executionRate)
                )
            }
            throw error
        }
    }
}
