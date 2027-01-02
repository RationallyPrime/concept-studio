import ConceptCore
import Foundation
import Observation

struct ComputeJob: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case training, referenceBuild, render, upscale

        var title: String {
            switch self {
            case .training: "Train adapter"
            case .referenceBuild: "Build reference"
            case .render: "Render take"
            case .upscale: "Upscale media"
            }
        }
    }

    enum State: String, Codable {
        case planned, waiting, preparing, submitted, running, unknown, collecting, retained, done, failed

        var label: String {
            switch self {
            case .unknown: "Status unknown"
            case .waiting: "Waiting for your go"
            default: rawValue.capitalized
            }
        }

        var occupiesGPU: Bool {
            [.preparing, .submitted, .running, .unknown, .collecting].contains(self)
        }
    }

    let id: UUID
    let kind: Kind
    let enqueuedAt: Date
    var originPath: String
    var bookmark: Data?
    var request: ComputeJobRequest?
    var inputDigests: [String: String]?
    var state: State
    var remoteID: String?
    var podID: String?
    var externalEndpoint: URL?
    var budget: Double?
    var ceiling: Double?
    var baseline: Double?
    var preparationFailure: String?
    var cost: Double?
    var startedAt: Date?
    var finishedAt: Date?
    var stopRequested: Bool?
    var serverlessExpiry: Date?
    /// When the links to the job's private files stop working. A job has to start before this.
    var linksExpire: Date?

    static let reviewRenderAgain = "Remove this unsent job and reopen its project for a new Serverless quote."

    var needsRenderReview: Bool {
        guard state == .waiting, kind == .render else { return false }
        if case let .render(_, _, external?, _) = request { return external.host == "api.runpod.ai" }
        return true
    }

    var isPendingRefPack: Bool {
        kind == .referenceBuild && externalEndpoint?.host == "api.runpod.ai" && state.occupiesGPU
    }

    var isServerlessCockpit: Bool {
        guard kind == .render, externalEndpoint?.host == "api.runpod.ai",
              case .render(_, _, nil, _) = request else { return false }
        return true
    }

    var isServerlessRender: Bool {
        if isServerlessCockpit { return true }
        guard kind == .render, externalEndpoint?.host == "api.runpod.ai" else { return false }
        if case let .fittingExamPair(approval) = request { return approval.serverless != nil }
        return request?.productionScene != nil || request?.isStills == true
    }

    /// Training, RefPack builds and upscales keep to their own pod, so a serverless take can run beside them.
    var runsBesideServerless: Bool {
        kind != .render && podID != nil && externalEndpoint == nil
    }

    var canRequestHubStop: Bool {
        isServerlessRender && state.occupiesGPU && remoteID?.isEmpty == false && stopRequested != true
    }

    var operationTitle: String?
    var upstreamFinishID: UUID?
    var detail = ""

    var title: String {
        if case .stills = request { return "H3 Image · " + id.uuidString.prefix(8) }
        if case let .fittingExamPair(approval) = request {
            return "Fitting exam pair \(approval.pair) · " + id.uuidString.prefix(8)
        }
        if request?.productionScene != nil { return (operationTitle ?? kind.title) + " · " + id.uuidString.prefix(8) }
        return kind.title
    }

    var originName: String {
        URL(fileURLWithPath: originPath).lastPathComponent
    }

    init(id: UUID = UUID(), kind: Kind, origin: URL, state: State = .waiting) {
        self.id = id
        self.kind = kind
        originPath = origin.standardizedFileURL.path
        enqueuedAt = Date()
        self.state = state
    }
}

struct ComputeDispatchGrant: Equatable {
    let jobID: UUID
    let podID: String?
    let external: URL?
}

/// Commits each admission before a remote POST. An uncertain submission holds the slot until
/// the matching run or prompt is collected, fails definitively, or its pod is confirmed stopped.
@MainActor @Observable
final class ComputeJobList {
    private(set) var records: [ComputeJob] {
        didSet { changed() }
    }

    @ObservationIgnored var changed: () -> Void = {}
    @ObservationIgnored var nativeStops = Set<UUID>()
    @ObservationIgnored private var interruptedPreparations: Set<UUID>
    @ObservationIgnored var ready: () -> Void = {}
    @ObservationIgnored var scheduledOn: ComputeDispatchGrant?
    @ObservationIgnored var lastAutomaticAttempt: ComputeDispatchGrant?
    @ObservationIgnored var permitsDispatch: (String?, URL?) -> Bool = { _, _ in true }
    @ObservationIgnored var save: ([ComputeJob]) throws -> Void
    @ObservationIgnored var makeBookmark: (URL) throws -> Data = ProjectBookmark.create
    @ObservationIgnored var resolveBookmark: (Data) throws -> URL = { try ProjectBookmark.resolve($0).url }

    init(records: [ComputeJob] = [], save: @escaping ([ComputeJob]) throws -> Void = { _ in }) {
        self.records = records
        interruptedPreparations = Set(records.filter { $0.state == .preparing }.map(\.id))
        self.save = save
    }

    // periphery:ignore - tests reopen a saved queue with it, on a session that already exists
    func restore(_ records: [ComputeJob]) {
        self.records = records
        interruptedPreparations = Set(records.filter { $0.state == .preparing }.map(\.id))
    }

    func recoverPreparation(_ job: ComputeJob, ifUnsubmitted: () throws -> Bool = { true }) throws -> Bool {
        guard interruptedPreparations.contains(job.id), job.state == .preparing,
              records.first(where: { $0.id == job.id })?.state == .preparing,
              try ifUnsubmitted() else { return false }
        try update(job.id, state: .waiting, detail: job.detail)
        interruptedPreparations.remove(job.id)
        return true
    }

    private func store(_ job: ComputeJob) throws {
        var updated = records
        if let index = updated.firstIndex(where: { $0.id == job.id }) { updated[index] = job } else {
            updated.append(job)
        }
        try save(updated)
        records = updated
    }

    /// Record the attempt before POST, even for a build started outside the queue.
    func beginReferenceBuild(_ build: inout ComputeJob) throws {
        guard !records.contains(where: \.isPendingRefPack) else {
            throw StudioError.message("Check the previous RefPack build in Compute.")
        }
        build.detail = "No RefPack job ID. The job may still be running. Check RunPod before retrying."
        var row = build
        row.state = .unknown
        try store(row)
    }

    /// A queued build keeps its existing identity.
    func finishReferenceBuild(_ build: ComputeJob, state: ComputeJob.State, detail: String) throws {
        let wasQueued = records.contains { $0.id == build.id && ($0.state == .waiting || $0.isPendingRefPack) }
        var row = build
        row.state = state
        row.finishedAt = Date()
        row.detail = detail
        try store(row)
        if wasQueued { ready() }
    }

    func resolve(_ original: ComputeJob, in folder: URL, forDispatch: Bool) async throws -> ComputeJob {
        guard var job = records.first(where: { $0.id == original.id }), job.state == original.state else {
            throw CancellationError()
        }
        let old = URL(fileURLWithPath: job.originPath, isDirectory: true)
        guard let request = job.request else { return job }
        let rebased = try request.rebased(from: old, into: folder, forDispatch: forDispatch)
        if forDispatch, !rebased.inputFiles.isEmpty,
           old.standardizedFileURL.path != folder.standardizedFileURL.path || job.inputDigests != nil {
            guard let expected = job.inputDigests, try await rebased.inputDigests(in: folder) == expected else {
                throw StudioError
                    .message("The saved job inputs have changed. Remove this request and review the source files.")
            }
        }
        guard let current = records.first(where: { $0.id == job.id }), current == job else { throw CancellationError() }
        if folder.standardizedFileURL.path != job.originPath {
            job.originPath = folder.standardizedFileURL.path
            job.request = rebased
            try store(job)
        }
        return job
    }

    func trainingJobs(in folder: URL, selectedRun: String?) -> [ComputeJob] {
        let matches = records.filter { $0.kind == .training && $0.originPath == folder.standardizedFileURL.path }
        if let selectedRun, !selectedRun.isEmpty {
            return matches.filter { $0.remoteID == selectedRun }
        }
        return matches.last.map { [$0] } ?? []
    }

    @discardableResult
    func planTraining(in folder: URL) throws -> ComputeJob {
        if let plan = records.last(where: {
            $0.kind == .training && $0.originPath == folder.standardizedFileURL.path && $0.state == .planned
        }) { return plan }
        let job = ComputeJob(kind: .training, origin: folder, state: .planned)
        try store(job)
        return job
    }

    @discardableResult
    func enqueue(_ proposed: ComputeJob, in folder: URL) throws -> ComputeJob {
        var job = proposed
        guard [.planned, .waiting].contains(records.first { $0.id == job.id }?.state ?? job.state) else {
            throw StudioError.message("Check the existing Compute job before submitting it again.")
        }
        job.bookmark = try makeBookmark(folder)
        job.state = .waiting
        try store(job)
        return job
    }
}

extension ComputeJobList {
    /// Stop intent is synchronous. A late successful movie is kept but cannot authorize a new charge.
    func requireDelivered(_ id: UUID) throws {
        guard !nativeStops.contains(id), let row = records.first(where: { $0.id == id }),
              row.isServerlessRender, row.state == .done, row.stopRequested != true else {
            throw CancellationError()
        }
    }

    func enqueueTakes(_ takes: [TakeRecord], sceneID: String, in project: ProductionProject, budget: Double?) throws {
        guard !takes.isEmpty, Set(takes.map(\.id)).count == takes.count,
              takes.allSatisfy({ take in !records.contains { $0.id == take.id } }) else {
            throw StudioError.message("Queue fresh attempts only.")
        }
        try project.checkPendingCockpitTake()
        for take in takes {
            try H3CockpitGraph.checkStockSampling(in: take.request.graph)
        }
        if takes.contains(where: { $0.origin == "replay" }) {
            throw StudioError.message(
                "Exact replay needs verified image, model and node-pack revisions. This H3 lease does not report them."
            )
        }
        guard takes.allSatisfy({ take in
            if take.execution.renderEndpoint != nil {
                guard budget == nil, take.cost.operationQuote == nil,
                      let rate = take.cost.approvedHourlyRate, rate.isFinite, rate > 0 else { return false }
                guard let price = take.cost.serverlessQuote else { return take.operationTitle == nil }
                return price.hourlyRate == rate && price.seconds >= H3VideoVariant.timeout
            }
            guard let budget, budget.isFinite, budget > 0, take.cost.serverlessQuote == nil else { return false }
            return take.operationTitle == nil || take.cost.operationQuote?.budget == budget
        }) else {
            throw StudioError.message("Review the price of each operation before queueing.")
        }
        let grant = try makeBookmark(project.directory)
        var directories: [URL] = []
        var added: [ComputeJob] = []
        do {
            for var take in takes {
                var job = ComputeJob(id: take.id, kind: .render, origin: project.directory)
                job.request = take.finish == nil ? .productionTake(sceneID: sceneID, shotID: take.shotID)
                    : .productionFinish(sceneID: sceneID, shotID: take.shotID)
                job.operationTitle = take.operationTitle
                job.upstreamFinishID = take.finish?.upstreamFinishID
                if let previous = job.upstreamFinishID {
                    if take.execution.renderEndpoint != nil {
                        try requireDelivered(previous)
                    } else {
                        job.state = .planned
                    }
                }
                job.ceiling = take.cost.operationQuote?.budget
                job.budget = budget
                job.bookmark = grant
                take.cost.appliedJobCap = budget
                take.execution.queuedAt = job.enqueuedAt
                try directories.append(project.publishNewTake(take, sceneID: sceneID))
                added.append(job)
            }
            let updated = records + added
            try save(updated)
            records = updated
        } catch {
            for url in directories {
                try? FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    func shotTakes(in project: ProductionProject, sceneID: String, shotID: String) throws -> [TakeRecord] {
        try recoverOrphans(project.takes(sceneID: sceneID, shotID: shotID), in: project, sceneID: sceneID)
    }

    func sceneFinishes(in project: ProductionProject, sceneID: String) throws -> [TakeRecord] {
        try recoverOrphans(project.finishes(sceneID: sceneID), in: project, sceneID: sceneID)
    }

    func takeFinishes(in project: ProductionProject, sceneID: String, shotID: String) throws -> [TakeRecord] {
        try recoverOrphans(project.takeFinishes(sceneID: sceneID, shotID: shotID), in: project, sceneID: sceneID)
    }

    private func recoverOrphans(
        _ attempts: [TakeRecord],
        in project: ProductionProject,
        sceneID: String
    ) throws -> [TakeRecord] {
        var takes = attempts
        let admitted = Set(records.map(\.id))
        for index in takes.indices where takes[index].execution.state == .waiting &&
            takes[index].execution.submittedAt == nil && !admitted.contains(takes[index].id) {
            // A crash between publishing project receipts and committing the batch in Compute.
            takes[index].execution.state = .failed
            takes[index].execution.failure = "Queueing was interrupted before submission. Review and retry."
            try project.saveTake(takes[index], sceneID: sceneID)
        }
        return takes
    }
}

extension ComputeJobList {
    func dispatch(
        _ id: UUID, podID: String?, external: URL? = nil, ceiling: Double?, spend: Double?,
        preparingAfter previous: UUID? = nil
    ) throws {
        guard var job = records.first(where: { $0.id == id }), job.state == .waiting,
              podID != nil || external != nil, permitsDispatch(podID, external),
              scheduledOn == nil || scheduledOn == ComputeDispatchGrant(jobID: id, podID: podID, external: external)
              || (external?.host == "api.runpod.ai" && scheduledOn?.podID != nil)
        else {
            throw StudioError.message("This job is waiting for a compatible GPU in Compute.")
        }
        if let previous {
            guard !nativeStops.contains(previous),
                  let prior = records.first(where: { $0.id == previous }),
                  prior.stopRequested != true, prior.isServerlessRender, prior.remoteID != nil,
                  prior.state.occupiesGPU || prior.state == .done else { throw CancellationError() }
        }
        let serverless = external?.host == "api.runpod.ai"
        let podBesideServerless = job.kind != .render && podID != nil && external == nil
        let active = records.filter {
            $0.state.occupiesGPU
                && !(serverless && $0.runsBesideServerless)
                && !(podBesideServerless && $0.isServerlessRender)
        }
        let overlap = active.count == 1 && active.first?.id == previous &&
            active.first?.isServerlessRender == true && active.first?.remoteID != nil &&
            active.first?.externalEndpoint != external && serverless &&
            active.first?.stopRequested != true && active.first?.originPath == job.originPath
        let nextWaitingID: UUID? = if serverless, job.kind == .render {
            records.first(where: { $0.state == .waiting && $0.kind == .render })?.id
        } else if podBesideServerless {
            records.first(where: { $0.state == .waiting && $0.kind != .render })?.id
        } else {
            records.first(where: { $0.state == .waiting })?.id
        }
        guard active.isEmpty || overlap, nextWaitingID == id else {
            throw StudioError.message("This job is waiting behind an earlier Compute job.")
        }
        guard let destination = job.bookmark else { throw StudioError.message("Open the job’s original folder.") }
        _ = try resolveBookmark(destination)
        let retry = job.podID == podID && podID != nil && job.baseline != nil
        let applied = retry ? [ceiling, job.ceiling].compactMap(\.self).min() : ceiling
        if let spend, let applied, spend >= applied {
            throw StudioError.message("This job needs a new spending approval before it can start.")
        }
        job.podID = podID
        job.externalEndpoint = external
        job.ceiling = applied
        if !retry {
            job.baseline = spend
            job.startedAt = Date()
        }
        job.preparationFailure = nil
        job.state = .preparing
        try store(job)
    }

    /// Only before prompt submission. Retain the absolute ceiling and original spend observation across retries.
    func waitAfterPreparation(
        _ id: UUID, podID: String, reason: String, spend: Double?, refusedStartDetail: String? = nil
    ) throws {
        guard var job = records.first(where: { $0.id == id }), job.podID == podID,
              job.state == (refusedStartDetail == nil ? .preparing : .unknown) else {
            return
        }
        lastAutomaticAttempt = ComputeDispatchGrant(jobID: id, podID: podID, external: nil)
        job.state = .waiting
        if let refusedStartDetail { job.detail = refusedStartDetail }
        job.preparationFailure = reason
        job.cost = spend.flatMap { observation in job.baseline.map { max(0, observation - $0) } }
        try store(job)
    }

    func update(
        _ id: UUID,
        state: ComputeJob.State,
        remoteID: String? = nil,
        detail: String = "",
        spend: Double? = nil,
        executionCost: Double? = nil
    ) throws {
        guard var job = records.first(where: { $0.id == id }) else { return }
        if [.done, .failed, .retained].contains(job.state), state.occupiesGPU { return }
        // An intermediate cost is only a partial observation. Leave an unmeasured final render total unknown.
        if job.kind == .render, [.done, .failed].contains(state), state != job.state, spend == nil {
            job.cost = executionCost
        }
        job.state = state
        if let remoteID { job.remoteID = remoteID }
        job.detail = detail
        if let spend, let baseline = job.baseline { job.cost = max(0, spend - baseline) }
        if let executionCost { job.cost = executionCost }
        // Failed collection attempts do not extend the worker’s retention window.
        if state == .retained {
            job.finishedAt = job.finishedAt ?? Date()
        } else if state == .done || state == .failed {
            job.finishedAt = Date()
        }
        if [.done, .failed].contains(state),
           let next = records.firstIndex(where: { $0.upstreamFinishID == id && $0.state == .planned }),
           let index = records.firstIndex(where: { $0.id == id }) {
            // Publish the first job's outcome and its dependent's eligibility in the same durable queue write.
            var updated = records
            updated[index] = job
            if state == .done {
                updated[next].state = .waiting
            } else {
                updated[next].state = .failed
                updated[next].detail = SceneFinish.missingUpscale
                updated[next].finishedAt = job.finishedAt
            }
            try save(updated)
            records = updated
        } else { try store(job) }
        if job.finishedAt != nil { ready() }
    }

    /// Advance to the next paid stage only after the previous ticket has been collected.
    func advanceToRenderer(_ id: UUID, encoderJob: String, endpoint: URL) throws {
        guard var job = records.first(where: { $0.id == id }), job.isServerlessRender,
              job.remoteID == encoderJob, job.state.occupiesGPU, job.stopRequested != true, !nativeStops.contains(id),
              !records.contains(where: { $0.id != id && $0.state.occupiesGPU && !$0.runsBesideServerless }),
              permitsDispatch(nil, endpoint) else { throw CancellationError() }
        job.externalEndpoint = endpoint
        job.remoteID = nil
        // Keep the encoder expiry until beginServerlessSubmission arms the new ticket.
        job.state = .preparing
        job.detail = "Preparing the next render."
        try store(job)
    }

    func beginServerlessSubmission(_ id: UUID, lifetime: TimeInterval, linksExpire: Date? = nil) throws {
        guard var job = records.first(where: { $0.id == id }), job.isServerlessRender, job.state == .preparing
        else { throw CancellationError() }
        job.state = .unknown
        job.serverlessExpiry = Date().addingTimeInterval(lifetime)
        job.linksExpire = linksExpire
        job.detail = "Waiting for RunPod to acknowledge the take."
        try store(job)
    }

    func confirmStopRequest(_ id: UUID) throws {
        guard var job = records.first(where: { $0.id == id }), job.state.occupiesGPU else { return }
        job.stopRequested = true
        try store(job)
    }

    func cancelWaiting(_ id: UUID) throws {
        guard let job = records.first(where: { $0.id == id }), job.state == .waiting else { return }
        let detail = TakeExecution.StopReason.removed.rawValue
        if let request = job.request, let sceneID = request.productionScene {
            guard let bookmark = job.bookmark else { throw StudioError.message("Restore the project folder.") }
            let folder = try resolveBookmark(bookmark)
            let access = folder.startAccessingSecurityScopedResource()
            defer { if access { folder.stopAccessingSecurityScopedResource() } }
            let project = try ProductionProject.open(at: folder)
            var take = try request.productionAttempt(id, in: project)
            guard take.execution.submittedAt == nil
            else { throw StudioError.message("Check this submitted job first.") }
            take.execution.state = .failed
            take.execution.failure = detail
            try project.saveTake(take, sceneID: sceneID)
        }
        try update(id, state: .failed, detail: detail)
    }

    func uncollectedOutputs(on podID: String, kinds: [ComputeJob.Kind]? = nil) -> [String] {
        records.filter { $0.podID == podID && ($0.state.occupiesGPU || $0.state == .retained)
            && (kinds?.contains($0.kind) ?? true)
        }
        .map { $0.title + " · " + ($0.remoteID ?? $0.id.uuidString) }
    }

    func confirmStopped(podID: String, temporaryOutputs: Bool = false) throws {
        for job in records where job.podID == podID
            && (job.state.occupiesGPU || (temporaryOutputs && job.state == .retained)) {
            if temporaryOutputs {
                try update(job.id, state: .failed, detail: "Pod stopped. Check your project for downloaded files.")
            } else {
                try update(job.id, state: .retained, detail: "Pod stopped. Check its retained outputs.")
            }
        }
    }

    func observeActive(podID: String, remoteID: String, kind: ComputeJob.Kind? = nil) throws {
        guard let job = records.last(where: { $0.podID == podID && $0.remoteID == remoteID &&
                (kind == nil || kind == $0.kind) && [.submitted, .unknown].contains($0.state)
        }) else { return }
        try update(job.id, state: .running, detail: job.detail)
    }

    func origin(ofTrainingRun runID: String) throws -> URL? {
        guard let job = records.last(where: { $0.kind == .training && $0.remoteID == runID }) else { return nil }
        guard let grant = job.bookmark
        else { throw StudioError.message("Restore access to the run's original folder.") }
        return try resolveBookmark(grant)
    }

    func adoptTrainingHistory(_ runs: [TrainingRun], in folder: URL, active: String?, podID: String?) throws {
        for run in runs where !records.contains(where: { $0.kind == .training && $0.remoteID == run.runID }) {
            var job = ComputeJob(kind: .training, origin: folder)
            job.remoteID = run.runID
            job.bookmark = try makeBookmark(folder)
            job.startedAt = run.startedAt
            job.cost = run.estimatedGPUCostUSD
            job.ceiling = run.gpuBudgetUSD
            job.podID = run.runID == active ? podID : nil
            job.detail = run.result?.summary ?? "Check this run’s saved storage."
            switch run.result?.state {
            case .training: job.state = job.podID == nil ? .retained : .unknown
            case .pending: job.state = job.podID == nil ? .retained : .collecting
            case .failed: job.state = .failed
            case .pushed, .saved: job.state = .done
            case nil: job.state = .retained
            }
            if !job.state.occupiesGPU { job.finishedAt = run.updatedAt }
            try store(job)
        }
    }

    func settleTraining(_ result: TrainingResult, podID: String?, spend: Double?) throws {
        guard let job = records.last(where: {
            $0.kind == .training && $0.remoteID == result.runID && $0.podID == podID
        }), job.state != .waiting else { return }
        let state: ComputeJob.State = switch result.state {
        case .training: .running
        case .pending: .collecting
        case .saved, .pushed: .done
        case .failed: .failed
        }
        try update(job.id, state: state, detail: result.summary, spend: spend)
    }
}

extension ComputeJobList {
    func hasUncollectedRetainedTake(in origin: URL, sceneID: String, shotID: String) -> Bool {
        let path = origin.standardizedFileURL.path
        return records.contains {
            $0.isServerlessRender && $0.state == .retained && $0.originPath == path
                && $0.request?.productionScene == sceneID && $0.request?.productionShot == shotID
        }
    }

    func hasUncollectedRetainedStills(in origin: URL) -> Bool {
        let path = origin.standardizedFileURL.path
        return records.contains {
            $0.isServerlessRender && $0.request?.isStills == true && $0.state == .retained && $0.originPath == path
        }
    }
}
