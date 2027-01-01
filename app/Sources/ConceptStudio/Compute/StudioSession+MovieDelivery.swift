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
        var source = job
        var resends = 0
        while true {
            try Task.checkCancellation()
            let read = try await client.stream(of: source, on: endpoint)
            try pages.save(read.items)
            switch read.state {
            case .completed:
                if completed, read.items.isEmpty {
                    if let take, client.render?.isNative == true, resends < 3, await !pages.isWhole(
                        for: take.serverlessFileExtension, retainLatent: take.execution.retainLatent == true
                    ) {
                        message = "Part of the movie was lost on the way. Asking the worker to send it again…"
                        source = try await client.requestResend(of: job, on: endpoint)
                        try pages.restart()
                        resends += 1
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
                if read.items.isEmpty { try await Task.sleep(for: .seconds(2)) }
            case .failed, .timedOut, .cancelled:
                // The worker no longer has the take. The render itself finished, so report the missing data.
                if source != job {
                    try pages.finish()
                    return pages
                }
                throw StoppedRender(status: read.state)
            }
        }
    }
}
