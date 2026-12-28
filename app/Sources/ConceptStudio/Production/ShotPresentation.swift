import Foundation

enum ProductionShotState: Equatable {
    case empty, planned, queued, preparing, rendering, arrived, chosen, failed, blocked

    var title: String {
        switch self {
        case .empty: "Empty"
        case .planned: "Planned"
        case .queued: "Queued"
        case .preparing: "Preparing"
        case .rendering: "Rendering"
        case .arrived: "Takes arrived"
        case .chosen: "Chosen"
        case .failed: "Failed"
        case .blocked: "Blocked"
        }
    }
}

struct ShotPresentation {
    let state: ProductionShotState
    let detail: String
    let job: ComputeJob?

    init(
        planned: Bool,
        jobs: [ComputeJob],
        issues: [String],
        startup: String? = nil,
        abandonedFailure: String? = nil,
        arrived: Bool,
        chosen: Bool
    ) {
        let active = jobs.first { $0.state.occupiesGPU || $0.state == .retained }
        job = active ?? jobs.first { $0.state == .waiting } ?? jobs.last
        switch job?.state {
        case .unknown, .retained:
            state = .blocked
            detail = "Check the original job in Compute before retrying. " + (job?.detail ?? "")
        case .collecting:
            state = .preparing
            detail = "Collecting outputs into this shot."
        case .preparing, .submitted:
            state = .preparing
            if job?.isServerlessRender == true {
                detail = job?.state == .submitted ? "Submitted to RunPod Serverless." : "Preparing the Serverless request."
            } else {
                detail = job?.state == .submitted ? "Submitted. Waiting for the render pod to report activity."
                    : "Preparing inputs on the approved pod. Billing has started."
            }
        case .running:
            state = .rendering
            detail = job?.isServerlessRender == true ? "RunPod Serverless is rendering this take."
                : "The render pod reports this take is running."
        case .waiting:
            if let startup {
                state = .preparing
                detail = startup
                return
            }
            state = .queued
            detail = (job?.title ?? "Job") + " is waiting in Compute."
        default:
            if !issues.isEmpty {
                state = .blocked
                detail = issues.joined(separator: "\n")
            } else if let abandonedFailure {
                state = .failed
                detail = abandonedFailure
            } else if let job, job.state == .failed {
                state = .failed
                let spent = job.cost.map { "Estimated job spend " + StudioMoney.format($0) } ?? "Job spend unknown"
                detail = [job.detail, spent].filter { !$0.isEmpty }.joined(separator: " · ")
            } else if chosen {
                state = .chosen
                detail = "The scene uses the marked print."
            } else if arrived {
                state = .arrived
                detail = "Compare these takes at the same shot frame."
            } else {
                state = planned ? .planned : .empty
                detail = planned ? "Ready to queue in Compute." : ShotPlan.emptyShotMessage
            }
        }
    }
}

/// Attach only to the acknowledged prompt on the ready lease that owns this job.
struct ShotLivePrompt: Equatable {
    let server: URL
    let client: UUID
    let prompt: String

    init?(job: ComputeJob?, podID: String?, server: URL?) {
        guard let job, job.state == .submitted || job.state == .running,
              let podID, job.podID == podID, let server, let prompt = job.remoteID else { return nil }
        self.server = server
        client = job.id
        self.prompt = prompt
    }
}

/// Viewing history belongs to this Mac. Only playable takes displayed by the shot count as seen.
enum ShotTakeVisits {
    private static func key(_ projectID: UUID, _ sceneID: String, _ shotID: String) -> String {
        "production.viewedTakes.\(projectID).\(sceneID).\(shotID)"
    }

    static func newTakes(
        in takes: [TakeRecord], projectID: UUID, sceneID: String, shotID: String,
        chosen: String? = nil, chosenAt: Date? = nil, defaults: UserDefaults = .standard
    ) -> [TakeRecord] {
        let seen = Set(defaults.stringArray(forKey: key(projectID, sceneID, shotID)) ?? [])
        let choice = takes.first { $0.id.uuidString == chosen }?.completedMovie
        let since = choice.map { chosenAt ?? $0.downloadedAt } ?? .distantPast
        return takes.filter { take in
            guard let movie = take.completedMovie else { return false }
            return take.shotID == shotID && take.id.uuidString != chosen
                && !seen.contains(take.id.uuidString) && (take.execution.deliveredAt ?? movie.downloadedAt) > since
        }
    }

    static func record(
        _ takes: [TakeRecord], projectID: UUID, sceneID: String, shotID: String, defaults: UserDefaults = .standard
    ) {
        let ids = takes.filter { $0.shotID == shotID && $0.completedMovie != nil }
            .map(\.id.uuidString)
        guard !ids.isEmpty else { return }
        let name = key(projectID, sceneID, shotID)
        let seen = Set(defaults.stringArray(forKey: name) ?? [])
        defaults.set(Array(seen.union(ids)), forKey: name)
    }
}

extension ShotPage {
    var jobs: [ComputeJob] {
        session.compute.jobs.records.filter {
            guard case let .productionTake(sceneID, shotID) = $0.request else { return false }
            return sceneID == scene.id && shotID == shot.id && $0.originPath == project.directory.standardizedFileURL
                .path
        }
    }

    var finishJobs: [ComputeJob] {
        session.compute.jobs.records.filter {
            $0.request == .productionFinish(sceneID: scene.id, shotID: shot.id)
                && $0.originPath == project.directory.standardizedFileURL.path
        }
    }

    func nextShot() {
        if let index = scene.shots.firstIndex(where: { $0.id == shot.id }), index + 1 < scene.shots.count {
            session.openScene(scene.id, shotID: scene.shots[index + 1].id)
        } else { session.openScene(scene.id, edit: true) }
    }

    func stopTake(_ take: TakeRecord) {
        guard !store.isReadOnly, let job = jobs.first(where: { $0.id == take.id }) else { return }
        Task {
            do {
                if job.state == .waiting {
                    try session.compute.jobs.cancelWaiting(job.id)
                } else if take.execution.renderEndpoint != nil {
                    try await session.requestHubStop(job.id)
                } else if let prompt = livePrompt, prompt.client == take.id {
                    let client = try CockpitComfyClient(baseURL: prompt.server)
                    if try await client.stop(promptID: prompt.prompt) {
                        try session.compute.jobs.confirmStopRequest(job.id)
                    }
                    if !session.busy, let current = jobs.first(where: { $0.id == take.id }) {
                        session.checkComputeJob(current)
                    }
                } else {
                    throw StudioError.message("Open Compute to reconnect to this take’s GPU.")
                }
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
    }

    var livePrompt: ShotLivePrompt? {
        guard !store.isReadOnly else { return nil }
        let rental = session.compute.rental
        return ShotLivePrompt(
            job: jobs.first(where: { $0.state.occupiesGPU }),
            podID: rental.renderLease?.id,
            server: rental.renderLease?.endpoint
        )
    }
}
