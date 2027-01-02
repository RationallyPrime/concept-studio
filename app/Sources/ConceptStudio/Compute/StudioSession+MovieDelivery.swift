import ConceptCore
import Foundation

extension StudioSession {
    /// Stream reads consume items. Save each page locally so reconnecting never resubmits a paid job.
    /// A reply lost on the way takes its items with it. The RTX 5090 worker keeps its last takes and sends one again.
    func collectServerlessMovie(
        _ client: RunPodServerless, job: String, endpoint: RunPodServerless.Endpoint, takeID: UUID, output: URL,
        take: TakeRecord? = nil
    ) async throws -> ServerlessMovie {
        var pages = try ServerlessMovie(output: output)
        if pages.drained { return pages }
        var completed = false
        var source = pages.resends.last ?? job
        var outdated = false
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: source, on: endpoint)
            try pages.save(read.items)
            switch read.state {
            case .completed:
                if completed, read.items.isEmpty {
                    if let again = try await sendAgain(job, take, of: &pages, with: client, on: endpoint) {
                        source = again
                        completed = false
                        continue
                    }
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
                if read.state == .queued, !outdated {
                    outdated = await leaveQueue(client, job: job, endpoint: endpoint, takeID: takeID)
                }
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                guard source != job else {
                    let stopped = StoppedRender(status: read.state)
                    throw outdated && read.state == .cancelled ? RenderLinks.Expired() as any Error : stopped
                }
                // Stop cancelled an earlier request, so ask once more. Otherwise the worker no longer has the take.
                // The render itself finished, so report the missing data.
                if read.state == .cancelled,
                   let again = try await sendAgain(job, take, of: &pages, with: client, on: endpoint) {
                    source = again
                    completed = false
                    continue
                }
                try pages.finish()
                return pages
            }
        }
    }

    private func sendAgain(
        _ job: String, _ take: TakeRecord?, of pages: inout ServerlessMovie,
        with client: RunPodServerless, on endpoint: RunPodServerless.Endpoint
    ) async throws -> String? {
        guard let take, client.render?.isNative == true, pages.resends.count < 3, await !pages.isWhole(
            for: take.serverlessFileExtension, retainLatent: take.execution.retainLatent == true
        ) else { return nil }
        message = "Part of the movie was lost on the way. Asking the worker to send it again…"
        let again = try await client.requestResend(of: job, on: endpoint)
        try pages.restart(from: again)
        return again
    }

    /// The person's Stop cancelled the calling task, so each request runs in its own.
    func stopRender(
        _ id: UUID, resend: String?, with client: RunPodServerless?, on endpoint: RunPodServerless.Endpoint
    ) async {
        if let client, let resend {
            _ = await Task { try? await client.cancel(resend, on: endpoint) }.value
        }
        guard compute.jobs.records.first(where: { $0.id == id })?.canRequestHubStop == true else { return }
        do {
            try await Task { @MainActor in try await self.requestHubStop(id) }.value
        } catch {
            errorMessage = "RunPod did not confirm the stop. Check Compute. " + Self.describe(error)
        }
    }

    /// A worker that starts after the links expired would only be paid to fail.
    private func leaveQueue(
        _ client: RunPodServerless, job: String, endpoint: RunPodServerless.Endpoint, takeID: UUID
    ) async -> Bool {
        guard let links = compute.jobs.records.first(where: { $0.id == takeID })?.linksExpire,
              links < Date().addingTimeInterval(RenderLinks.margin) else { return false }
        return await (try? client.cancel(job, on: endpoint)) == true
    }

    /// The render's own status, with the time RunPod billed for sending its movie again.
    func renderStatus(
        of job: String, resends: [String], with client: RunPodServerless?,
        on endpoint: RunPodServerless.Endpoint, expiry: Date? = nil
    ) async -> RunPodServerless.Job? {
        guard let client, var status = try? await client.status(of: job, on: endpoint, expiry: expiry) else {
            return nil
        }
        for again in resends {
            guard let billed = status.executionMilliseconds,
                  let more = try? await client.status(of: again, on: endpoint).executionMilliseconds else { continue }
            status.executionMilliseconds = billed + more
        }
        return status
    }
}
