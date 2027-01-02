import Foundation

/// Watches the session for work that starts, ends or is about to be stopped.
@MainActor
final class WorkWatcher {
    private weak var session: StudioSession?
    private let notifications: StudioNotifications
    private var ledger = JobLedger()
    private var captioning: Set<String> = []
    private var budgetRequests: Set<UUID>?
    private var warned: Set<String> = []
    private var timer: Task<Void, Never>?

    init(session: StudioSession, notifications: StudioNotifications) {
        self.session = session
        self.notifications = notifications
        observe()
        timer = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(45))
                self?.read()
                self?.warnBeforeStops()
            }
        }
    }

    private func observe() {
        withObservationTracking {
            read()
        } onChange: { [weak self] in
            Task { @MainActor in self?.observe() }
        }
    }

    private func read() {
        guard let session else { return }
        let jobs = session.compute.jobs.records
        let pending = session.runPendingIDs
        announceBudgetRequests(Set(session.agentBudgets.waiting.map(\.id)))
        guard !session.demoMode else { return }
        if jobs.contains(where: \.state.occupiesGPU) || !pending.isEmpty { notifications.workStarted() }
        let waiting = Set(jobs.filter { session.compute.needsCollecting($0) }.map(\.id))
        ledger.events(from: jobs, waiting: waiting).forEach(notifications.post)
        if !captioning.isEmpty, pending.isEmpty { finishedCaptioning(captioning, in: session) }
        captioning = pending.isEmpty ? [] : captioning.union(pending)
    }

    private func announceBudgetRequests(_ waiting: Set<UUID>) {
        // The first look finds what was already waiting when Studio opened.
        let new = waiting.subtracting(budgetRequests ?? waiting)
        budgetRequests = waiting
        if !new.isEmpty { notifications.postAskingFirst(WorkEvent(kind: .budgetRequest, target: .agentBudgets)) }
    }

    private func finishedCaptioning(_ ids: Set<String>, in session: StudioSession) {
        let failed = session.errorMessage != nil
            || session.project?.images.contains { ids.contains($0.id) && $0.status == .failed } == true
        notifications.post(WorkEvent(
            kind: failed ? .captionsNeedYou : .captionsReady,
            target: .captions(folder: session.project?.directory)
        ))
    }

    /// Once for each rented GPU and each limit, about five minutes before it stops itself.
    func warnBeforeStops(now: Date = .now) {
        guard let session, !session.demoMode else { return }
        let gpu = session.compute.gpu
        if gpu.hasRunningPod, let saved = gpu.saved {
            warn(saved.pod.id, RentalStop.date(
                idleSince: gpu.stopsWhenIdle && !gpu.isTraining ? gpu.lastActivity : nil, idleMinutes: gpu.idleMinutes,
                spent: gpu.elapsedCost, limit: saved.budget, hourlyRate: saved.hourlyRate,
                stopTime: (gpu.pod ?? saved.pod).stopDate, now: now
            ), now: now)
        }
        let cockpit = session.compute.rental
        if let receipt = cockpit.receipt, !receipt.stopped, let id = receipt.id, let policy = receipt.protection {
            warn(id, RentalStop.date(
                idleSince: policy.keepsRunningWhenIdle == true ? nil : receipt.idleSince,
                idleMinutes: policy.idleMinutes, spent: receipt.observedSpendUSD ?? 0,
                limit: policy.spendingLimitUSD, hourlyRate: cockpit.hourlyRate,
                stopTime: cockpit.pod?.stopDate, now: now
            ), now: now)
        }
    }

    private func warn(_ pod: String, _ stop: Date?, now: Date) {
        guard let stop, stop.timeIntervalSince(now) <= 300 else {
            // The limit moved away again, so a later approach is worth saying.
            warned.remove(pod)
            return
        }
        guard stop > now, warned.insert(pod).inserted else { return }
        notifications.post(WorkEvent(kind: .rentalStopping))
    }
}

extension StudioSession {
    /// Opens what a notification was about, in the project it belongs to.
    func open(_ target: NotificationTarget) {
        switch target {
        case .compute: workspace = .compute
        case .agentBudgets: agentBudgets.isPresented = true
        case let .captions(folder):
            guard folder?.standardizedFileURL == project?.directory.standardizedFileURL else { return }
            showTraining(.captioning)
        case let .job(job): open(job)
        }
    }

    private func open(_ job: ComputeJob) {
        let origin = URL(fileURLWithPath: job.originPath).standardizedFileURL
        let inFilm = production?.directory.standardizedFileURL == origin
        if let scene = job.request?.productionScene {
            if inFilm {
                openScene(scene, shotID: job.request?.productionShot)
                shotStep = .takes
            } else if let folder = job.bookmark.flatMap({ try? compute.jobs.resolveBookmark($0) }) {
                openProject(url: folder, sceneID: scene)
            } else {
                workspace = .compute
            }
        } else if job.kind == .training, project?.directory.standardizedFileURL == origin {
            showTraining(.monitor)
        } else if job.kind == .referenceBuild || job.request?.isStills == true, inFilm {
            selectCast()
        } else {
            workspace = .compute
        }
    }
}
