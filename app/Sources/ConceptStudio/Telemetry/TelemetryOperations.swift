import ConceptCore
import Foundation

/// Resolve the model against the shipped table even for imported or custom training recipes.
struct TelemetryModel: Sendable {
    let value: String

    init?(row: ModelRow?) {
        guard let row, let bundled = ModelTable.shared.row(id: row.id) else { return nil }
        value = bundled.id
    }
}

enum TelemetryGPU: String, CaseIterable, Sendable {
    case h100 = "H100", h200 = "H200", a100 = "A100", b200 = "B200", b300 = "B300"
    case l40s = "L40S", a40 = "A40", rtx4090 = "RTX 4090", rtx5090 = "RTX 5090"
    case pro6000 = "RTX PRO 6000", other

    /// A new or custom provider label can only yield a known family or "other".
    static func family(of pod: RentedPod) -> Self {
        let label = pod.gpu.id ?? ""
        return allCases.first { family in
            guard family != .other, let match = label.range(of: family.rawValue, options: .caseInsensitive)
            else { return false }
            // "A40" must not claim an "RTX A4000".
            return label[match.upperBound...].first?.isNumber != true
        } ?? .other
    }
}

enum TelemetryImage: String, Sendable { case training, render, production }
enum TelemetryOutcome: String, Sendable { case succeeded, failed, cancelled, unknown }
enum TelemetryEndReason: String, Sendable { case user, idle, budget, error }

enum TelemetryRoute: String, Codable, Sendable {
    case firstLastFrame = "first_last_frame", reference, repair, finish, other

    init(branches: Set<H3CockpitGraph.Branch>) {
        if !branches.isDisjoint(with: H3CockpitGraph.references.map(\.0)) {
            self = .reference
        } else if !branches.isDisjoint(with: [.startFrame, .endFrame]) {
            self = .firstLastFrame
        } else { self = .other }
    }
}

extension TakeRecord {
    var telemetryRoute: TelemetryRoute {
        if finish != nil { return .finish }
        if repair != nil { return .repair }
        if request.routes.contains(where: { $0.method == .refpack }) { return .reference }
        return TelemetryRoute(branches: request.branches)
    }
}

@MainActor
extension CockpitReceipt {
    func recordEnd(_ outcome: TelemetryOutcome) {
        StudioTelemetry.shared.record(.renderEnded(
            route: telemetryRoute ?? .other, outcome: outcome, seconds: attemptedAt.map { Date().timeIntervalSince($0) }
        ))
    }
}

extension GPUWorkspace {
    /// Called when the agent stops training and output inspection establishes the outcome.
    func endTraining(_ run: TrainingRun?, _ state: TrainingResult.State, service: AgentService?) {
        let outcome: TelemetryOutcome = switch service?.state {
        case "stopped": .cancelled
        case "failed": .failed
        case "exited": state == .failed ? .failed : .succeeded
        default: state == .failed ? .failed : .unknown
        }
        recordTrainingEnd(run, outcome: outcome, at: billingDate())
        updateResult(state)
    }

    private func recordTrainingEnd(_ run: TrainingRun?, outcome: TelemetryOutcome, at now: Date) {
        guard !demoMode, let current = result, current.state == .training,
              current.reportedAttempt != .ended else { return }
        let seconds: TimeInterval? = if case let .started(start) = current.reportedAttempt {
            now.timeIntervalSince(start)
        } else { nil }
        result?.reportedAttempt = .ended
        telemetry.record(.trainingRunEnded(
            model: TelemetryModel(row: run?.modelRow()),
            outcome: outcome,
            seconds: seconds
        ))
    }

    func recordInterruptedTraining(at now: Date) {
        guard let current = result, current.runID == runID, resultIsOnThisPod(current) else { return }
        let lastTrainer = serviceInventory?.first { $0.name.hasPrefix("trainer-") && $0.runID == current.runID }
        guard lastTrainer?.active ?? isTraining else { return }
        let run = runHistory.first { $0.runID == current.runID } ?? saved?.run.flatMap {
            $0.runID == current.runID ? $0 : nil
        }
        recordTrainingEnd(run, outcome: .cancelled, at: now)
        persistResult()
    }

    func recordRentalStart(_ current: RentedPod) {
        guard !demoMode, current.isRunning else { return }
        telemetry.record(.rentalStarted(
            gpu: .family(of: current), cloud: current.resolvedCloud ?? saved?.cloud,
            image: hasProductionReceipt ? .production : .training
        ))
    }

    func recordRentalEnd(_ receipt: SavedPod, at now: Date, reason: TelemetryEndReason?) {
        guard !demoMode else { return }
        let watchdog: TelemetryEndReason? = switch lastWatchdogTrigger?.reason {
        case "budget_cap_reached": .budget
        case "idle_timeout_reached": .idle
        default: nil
        }
        telemetry.record(.rentalEnded(
            gpu: .family(of: receipt.pod), cloud: receipt.pod.resolvedCloud ?? receipt.cloud,
            image: hasProductionReceipt ? .production : .training, reason: reason ?? watchdog,
            seconds: now.timeIntervalSince(receipt.started)
        ))
    }
}

extension H3CockpitRun {
    static func telemetryRoute(stage: H3CockpitGraph.Stage, prompt: JSONObject) -> TelemetryRoute {
        if !stage.generates { return stage.enhances || stage.assembles ? .finish : .other }
        if prompt["192"]?.objectValue?["inputs"]?.objectValue?.pairs.contains(where: {
            $0.key.hasPrefix("item_") && $0.value.stringValue?.hasPrefix("refpack: ") == true
        }) == true { return .reference }
        return TelemetryRoute(branches: H3CockpitGraph.branches(in: prompt, guidance: nil))
    }
}

@MainActor
extension CockpitPodRental.Receipt {
    func reportTransition(to current: RentedPod, at now: Date, reason: TelemetryEndReason?) {
        if current.isRunning, lastProviderAt == nil, protection != nil {
            StudioTelemetry.shared.record(.rentalStarted(gpu: .family(of: current), cloud: .secure, image: .render))
        } else if !current.mayBeBilling, !stopped {
            StudioTelemetry.shared.record(.rentalEnded(
                gpu: .family(of: current), cloud: .secure, image: .render, reason: reason,
                seconds: protection.map { now.timeIntervalSince($0.startsAt) }
            ))
        }
    }
}

extension ComputeJob {
    var telemetryOperation: TelemetryOperation {
        switch kind {
        case .training: .training
        case .render: .render
        case .upscale, .referenceBuild: .studioWork
        }
    }
}
