import ConceptCore
import Foundation

extension FittingExam.ApprovedPairRender {
    func load(in folder: URL) throws -> FittingExam {
        try FittingExam.load(from: FittingExam.stateFileURL(examID: examID, in: folder))
    }

    func pendingFittingTake(for job: ComputeJob, in folder: URL) throws -> FittingExam.PlannedTake? {
        let exam = try load(in: folder)
        let (_, takes) = try exam.verifyApprovedRender(
            self, in: folder, allowRecordedApprovedTakes: true, requireCollectedOutputsIntact: false
        )
        return takes.first { $0.serverless?.computeID == job.id && $0.hasPendingSubmission }
    }

    func cost(for job: ComputeJob, in exam: FittingExam) -> Double? {
        guard let serverless else { return nil }
        let charges = approvedTakeCodes.compactMap { exam.take(forCode: $0)?.serverless }
            .filter { $0.computeID == job.id && $0.remoteID != nil }
        let times = charges.compactMap(\.executionMS)
        guard !times.isEmpty, times.count == charges.count else { return nil }
        return Double(times.reduce(0, +)) * serverless.price.hourlyRate / 3_600_000
    }
}

extension FittingExam {
    mutating func saveSubmission(
        for code: String, in folder: URL, update: (inout PlannedTake) -> Void
    ) throws {
        guard let loc = takeLocation(forCode: code) else { throw StudioError.message("Restore the blind pair.") }
        update(&transfers[loc.transferIndex].takes[loc.takeIndex])
        try save(in: folder)
    }

    mutating func finishSubmission(
        for code: String, in folder: URL, status: RunPodServerless.Job?
    ) throws {
        try saveSubmission(for: code, in: folder) {
            if let status, status.isTerminal, let ms = status.executionMilliseconds, ms >= 0 {
                $0.serverless?.executionMS = ms
            }
            $0.clientID = nil
            $0.promptID = nil
            $0.submittedAt = nil
        }
    }
}

extension StudioSession {
    /// Prepare and verify every approved payload before registering a paid pair. The caller owns
    /// one explicit approval, including the case where just one missing output was reviewed.
    @discardableResult
    func queueFittingExamPair(
        review: FittingExam.PairRenderReview, in folder: URL, token: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws -> ComputeJob {
        let approval = try review.requireApprovedRender()
        guard let quote = approval.serverless, compute.store.failure == nil else {
            throw StudioError.message("Check Compute and review this pair again.")
        }
        let saved = try approval.load(in: folder)
        let (transfer, takes) = try saved.verifyApprovedRender(
            approval, in: folder, allowRecordedApprovedTakes: false
        )
        let inputs = try await Task.detached(priority: .userInitiated) {
            try FittingExam.Inputs(exam: saved, transfer: transfer, takes: takes, in: folder)
        }.value
        let route = ServerlessRenderRoute.ref2va
        let provider = try requireServerlessComputeReady()
        var client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        guard quote.price.seconds == route.timeout, quote.revision == route.revision,
              try route.image() == quote.image else {
            throw StudioError.message("The render worker changed. Review the pair again.")
        }
        try requireServerlessAccount(quote.price.account)
        try await gpu.requireLicence(for: route)
        let hub = try await renderHub(token: token, transport: hubTransport)
            .access(to: route, privateInputs: !inputs.uploads.isEmpty)
        client.readsHub = !hub.token.isEmpty
        try await checkExamRate(client, quote: quote)
        let pins = try await fittingPins(for: inputs, quote: quote, hub: hub)
        let payloads = try takes.map { take in
            let payload = try inputs.payload(for: take, pins: pins)
            _ = try client.submission(payload)
            return payload
        }
        try Task.checkCancellation()
        try requireServerlessAccount(quote.price.account)
        try await storeRenderToken(hub.token, provider: provider)
        try requireServerlessAccount(quote.price.account)
        let endpoint = try await gpu.readyQueue(client, key: gpu.renderEndpointKey(route), image: quote.image)
        defer { gpu.releaseQueue(endpoint) }
        try await client.verifyRenderEndpoint(endpoint, route: route)
        try Task.checkCancellation()
        _ = try requireServerlessComputeReady()
        try requireServerlessAccount(quote.price.account)
        let jobs = compute.jobs
        var job = ComputeJob(kind: .render, origin: folder)
        job.request = .fittingExamPair(approval)
        job = try jobs.enqueue(job, in: folder)
        defer { jobs.nativeStops.remove(job.id) }
        do {
            try jobs.dispatch(job.id, podID: nil, external: endpoint.queueURL, ceiling: nil, spend: nil)
            try await renderFittingTakes(
                job, approval: approval, quote: quote, in: folder, client: client, endpoint: endpoint, hub: hub,
                requests: Array(zip(takes, payloads))
            )
        } catch {
            let row = jobs.records.first { $0.id == job.id }
            if row?.state == .waiting {
                try jobs.cancelWaiting(job.id)
            } else if row?.state == .preparing {
                let exam = try approval.load(in: folder)
                try jobs.update(
                    job.id, state: .failed, detail: "Review any remaining fitting take before sending.",
                    executionCost: approval.cost(for: job, in: exam)
                )
            }
            throw error
        }
        return jobs.records.first { $0.id == job.id } ?? job
    }

    private func checkExamRate(_ client: RunPodServerless, quote: FittingExam.ServerlessQuote) async throws {
        let rate = try await client.renderRate()
        try Task.checkCancellation()
        try requireServerlessAccount(quote.price.account)
        guard rate == quote.price.hourlyRate, !demoMode else {
            throw StudioError.message("The Serverless rate changed. Review the pair again.")
        }
    }

    private func renderFittingTakes(
        _ job: ComputeJob, approval: FittingExam.ApprovedPairRender, quote: FittingExam.ServerlessQuote,
        in folder: URL, client: RunPodServerless, endpoint: RunPodServerless.Endpoint,
        hub: RenderHub, requests: [(FittingExam.PlannedTake, JSONObject)]
    ) async throws {
        let jobs = compute.jobs
        var previous: String?
        for (i, request) in requests.enumerated() {
            let (take, payload) = request
            if let previous {
                do {
                    try jobs.advanceToRenderer(job.id, encoderJob: previous, endpoint: endpoint.queueURL)
                } catch {
                    try settleFittingPair(job, approval: approval, in: folder)
                    return
                }
            }
            try await checkExamRate(client, quote: quote)
            var exam = try approval.load(in: folder)
            let approved = try exam.verifyApprovedRender(approval, in: folder, allowRecordedApprovedTakes: true)
            guard approved.approvedTakes[i].recordedOutput == nil, !approved.approvedTakes[i].hasPendingSubmission,
                  !jobs.nativeStops.contains(job.id), jobs.permitsDispatch(nil, endpoint.queueURL),
                  gpu.renderEndpoint(.ref2va) == endpoint else {
                throw StudioError.message("The pair or queue changed. Review the remaining take again.")
            }
            // RunPod drops this job before its links expire.
            let (input, _) = try await client.linked(payload, hub: hub, on: endpoint, watched: false)
            try Task.checkCancellation()
            let code = take.blindCode
            let detail = "Fitting pair \(approval.pair) · take \(i + 1) of \(requests.count)"
            message = detail
            let attempt = UUID()
            try exam.saveSubmission(for: code, in: folder) {
                $0.serverless = .init(computeID: job.id, endpoint: endpoint, attempt: attempt)
                $0.submittedAt = Date()
                $0.clientID = attempt
            }
            let wait = (client.transport as? URLSessionTransport)?.timeout ?? 600
            do {
                try jobs.beginServerlessSubmission(job.id, lifetime: wait + client.lifetime)
            } catch {
                try exam.finishSubmission(for: code, in: folder, status: nil)
                throw error
            }
            let remote: String
            do {
                // Cancellation must wait for the acknowledgement to be saved.
                remote = try await Task { try await client.submit(input, to: endpoint) }.value
            } catch is RunPodServerless.SubmissionRejected {
                try exam.finishSubmission(for: code, in: folder, status: nil)
                try jobs.update(
                    job.id,
                    state: .failed,
                    detail: "RunPod refused this fitting take.",
                    executionCost: approval.cost(for: job, in: exam)
                )
                throw StudioError.message("RunPod refused the request. Review the remaining fitting take.")
            } catch {
                let notice = "No fitting job ID received. Check Compute before retrying. The request may be billing."
                try jobs.update(job.id, state: .unknown, detail: notice)
                throw StudioError.message(notice)
            }
            try exam.saveSubmission(for: code, in: folder) {
                $0.promptID = remote
                $0.serverless?.remoteID = remote
            }
            try jobs.update(job.id, state: .submitted, remoteID: remote, detail: detail)
            guard let current = jobs.records.first(where: { $0.id == job.id }) else { throw CancellationError() }
            try await collectFittingTake(current, approval: approval, in: folder)
            previous = remote
        }
        try settleFittingPair(job, approval: approval, in: folder)
    }

    func settleFittingPair(_ job: ComputeJob, approval: FittingExam.ApprovedPairRender, in folder: URL) throws {
        let exam = try approval.load(in: folder)
        let (_, takes) = try exam.pairTakes(for: approval.pair)
        let complete = takes.allSatisfy { exam.isOutputVerified(forCode: $0.blindCode, in: folder) }
        let detail = complete ? "Pair #\(approval.pair) saved into blind fitting exam."
            : "The available output is saved. Review the remaining take or restore a missing movie."
        try compute.jobs.update(
            job.id, state: complete ? .done : .failed, detail: detail, executionCost: approval.cost(for: job, in: exam)
        )
        message = detail
        if !complete { throw StudioError.message(detail) }
    }
}
