import SwiftUI

/// A job's status line in Compute, explained when it reports a failure.
struct JobDetail: View {
    let job: ComputeJob

    var body: some View {
        if job.state == .failed {
            FailureNotice(job.failureText, source: .worker, cost: job.cost)
        } else if FailureExplanation.of(job.detail) != nil {
            FailureNotice(job.detail)
        } else if !job.detail.isEmpty {
            Text(job.detail).textSelection(.enabled)
        }
    }
}

/// The same for the line under a shot.
struct ShotStatusDetail: View {
    let presentation: ShotPresentation

    var body: some View {
        if presentation.state == .failed {
            // A failed job's line also carries its spend; the notice states that itself.
            let job = presentation.job.flatMap {
                $0.state == .failed && presentation.detail.hasPrefix($0.detail) ? $0 : nil
            }
            FailureNotice(job?.failureText ?? presentation.detail, source: .worker, cost: job?.cost)
        } else if FailureExplanation.of(presentation.detail) != nil {
            FailureNotice(presentation.detail)
        } else {
            Text(presentation.detail).font(.callout)
        }
    }
}

extension ComputeJob {
    fileprivate var failureText: String {
        detail.isEmpty ? "No message came back with this failure." : detail
    }
}
