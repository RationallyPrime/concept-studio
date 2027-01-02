import Foundation

/// Where a clicked notification leads. It stays in memory: nothing about it travels with the notification.
enum NotificationTarget: Equatable {
    case job(ComputeJob)
    case captions(folder: URL?)
    case compute
    case agentBudgets
}

/// What someone is told about. The words are fixed, so no film, project, file or caption can appear in them.
struct WorkEvent: Equatable {
    enum Kind: Equatable {
        case takeReady, takeFailed, takeToCollect, sequenceReady, stillsReady, stillsFailed, refPackReady
        case refPackFailed, trainingFinished, trainingFailed, upscaleReady, upscaleFailed, resultToCollect
        case captionsReady, captionsNeedYou, rentalStopping, budgetRequest
    }

    let kind: Kind
    var target = NotificationTarget.compute

    var title: String {
        switch kind {
        case .takeReady: "Your take is ready"
        case .takeFailed: "A take did not finish"
        case .takeToCollect: "A take is waiting to be collected"
        case .sequenceReady: "Your sequence is ready"
        case .stillsReady: "Your pictures are ready"
        case .stillsFailed: "Your pictures did not finish"
        case .refPackReady: "Your RefPack is ready"
        case .refPackFailed: "A RefPack did not finish"
        case .trainingFinished: "Training finished"
        case .trainingFailed: "Training did not finish"
        case .upscaleReady: "Your upscale is ready"
        case .upscaleFailed: "An upscale did not finish"
        case .resultToCollect: "A result is waiting to be collected"
        case .captionsReady: "Captions are written"
        case .captionsNeedYou: "Captioning needs you"
        case .rentalStopping: "Your rented GPU is about to stop"
        case .budgetRequest: "An AI app asks for a budget"
        }
    }

    var body: String {
        switch kind {
        case .takeReady, .sequenceReady, .stillsReady, .refPackReady, .upscaleReady: "Open Studio to look."
        case .takeFailed, .stillsFailed, .refPackFailed, .upscaleFailed, .trainingFailed:
            "Open Studio to see what happened."
        case .takeToCollect, .resultToCollect: "Open Studio and collect it before it expires."
        case .trainingFinished: "Open Studio to check the result."
        case .captionsReady: "Open Studio to review them."
        case .captionsNeedYou: "Some could not be written. Open Studio to see why."
        case .rentalStopping: "It stops within five minutes. Open Studio to keep working or save results."
        case .budgetRequest: "Open Studio to approve or decline it."
        }
    }
}

/// Reads successive snapshots of the job list and reports what changed for the person.
struct JobLedger {
    private struct Seen {
        let state: ComputeJob.State
        let waits: Bool
    }

    private var known: [UUID: Seen]?

    /// `waiting` holds the finished jobs that only the person can still collect.
    mutating func events(from jobs: [ComputeJob], waiting: Set<UUID> = [], now: Date = .now) -> [WorkEvent] {
        let before = known
        known = Dictionary(jobs.map { ($0.id, Seen(state: $0.state, waits: waiting.contains($0.id))) }) { $1 }
        // The first snapshot is what was already there when Studio opened.
        guard let before else { return [] }
        return jobs.compactMap { job in
            if waiting.contains(job.id), before[job.id]?.waits != true, job.stopRequested != true {
                return WorkEvent(kind: isTake(job) ? .takeToCollect : .resultToCollect, target: .job(job))
            }
            return event(for: job, was: before[job.id]?.state, in: jobs, now: now)
        }
    }

    private func event(for job: ComputeJob, was: ComputeJob.State?, in jobs: [ComputeJob], now: Date) -> WorkEvent? {
        guard was != job.state, job.stopRequested != true else { return nil }
        // A finished RefPack build can arrive as a new row.
        let finishedNow = was == nil && job.finishedAt.map { now.timeIntervalSince($0) < 120 } == true
        guard was?.occupiesGPU == true || was == .retained || finishedNow else { return nil }
        let kind: WorkEvent.Kind? = switch job.state {
        case .done: finished(job, in: jobs)
        case .failed: failed(job)
        default: nil
        }
        return kind.map { WorkEvent(kind: $0, target: .job(job)) }
    }

    private func isTake(_ job: ComputeJob) -> Bool {
        job.kind == .render && job.request?.isStills != true
    }

    /// Takes queued together are one sequence: it is announced once, when the last of them is done.
    private func finished(_ job: ComputeJob, in jobs: [ComputeJob]) -> WorkEvent.Kind? {
        switch job.kind {
        case .training: return .trainingFinished
        case .referenceBuild: return .refPackReady
        case .upscale: return .upscaleReady
        case .render: break
        }
        if job.request?.isStills == true { return .stillsReady }
        guard let scene = job.request?.productionScene else { return .takeReady }
        let together = jobs.filter {
            $0.originPath == job.originPath && $0.request?.productionScene == scene
                && abs($0.enqueuedAt.timeIntervalSince(job.enqueuedAt)) < 2
        }
        guard together.count > 1 else { return .takeReady }
        return together.allSatisfy { $0.state == .done } ? .sequenceReady : nil
    }

    private func failed(_ job: ComputeJob) -> WorkEvent.Kind {
        switch job.kind {
        case .training: .trainingFailed
        case .referenceBuild: .refPackFailed
        case .upscale: .upscaleFailed
        case .render: job.request?.isStills == true ? .stillsFailed : .takeFailed
        }
    }
}

/// When a rented GPU will next stop: at its idle limit, its spending limit or the time RunPod stops it.
enum RentalStop {
    static func date(
        idleSince: Date?, idleMinutes: Int, spent: Double, limit: Double?, hourlyRate: Double?,
        stopTime: Date?, now: Date
    ) -> Date? {
        let idle = idleSince.map { $0.addingTimeInterval(Double(idleMinutes) * 60) }
        var budget: Date?
        if let limit, let hourlyRate, hourlyRate > 0 {
            budget = now.addingTimeInterval(max(0, limit - spent) / hourlyRate * 3600)
        }
        return [idle, budget, stopTime].compactMap(\.self).min()
    }
}
