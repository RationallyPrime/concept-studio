import Foundation

/// The provider establishes billing and a final stop. Only a fresh pod report establishes activity.
struct ComputePresentation {
    enum State: String {
        case none = "No GPU rented"
        case queued = "Jobs waiting"
        case preparing = "Pod starting"
        case running = "Pod running"
        case idle = "Pod idle"
        case stopping = "Stopping…"
        case stopped = "Pod stopped"
        case unknown = "Status unknown"
    }

    static let spendingNotice =
        "Spending and idle limits are conveniences, and RunPod's console is the record of what is running."

    static let serverlessExtras = "Worker startup, idle time before shutdown and container storage cost extra."
    static let refPackBilling = "RunPod Serverless charges for RefPack processing. " + serverlessExtras

    var state: State
    var detail: String
    var gpuName: String?
    var podID: String?
    var rate: Double?
    var spent: Double?
    var boundedEstimate = false
    var cap: Double?
    var started: Date?
    var agentAt: Date?
    var providerAt: Date?
    var idlePolicy: String?
    var protection: String?

    var spendText: String? {
        spent.map { (boundedEstimate ? "up to " : "") + StudioMoney.format($0) }
    }

    var charge: String {
        if state == .stopped {
            return [StudioMoney.perHour(0), spendText.map { "\($0) spent on this rental" }]
                .compactMap(\.self).joined(separator: " · ")
        }
        return [
            state == .stopping ? nil : rate.map(StudioMoney.perHour),
            spendText.map { spend in cap.map { "\(spend) of \(StudioMoney.format($0)) cap" } ?? spend },
        ].compactMap(\.self).joined(separator: " · ")
    }
}

@MainActor
extension ComputeService {
    func presentation(at now: Date) -> ComputePresentation {
        let count = (gpu.pod?.mayBeBilling == true ? 1 : 0) + (rental.mayBeBilling ? 1 : 0)
            + gpu.strayPods.count + unlistedRecovery.count
        if let pending = store.records.awaitingStop {
            var receipt = rental.receipt?.id == pending.id ? renderPresentation(at: now) : trainingPresentation(at: now)
            receipt.state = isStarting ? .stopping : .unknown
            receipt.detail = "waiting for RunPod to confirm stop of " + pending.id
            return receipt
        }
        if count > 1 || !gpu.strayPods.isEmpty || !unlistedRecovery.isEmpty {
            return .init(state: .unknown, detail: "\(count) possible billing pods · check recovery")
        }
        if let pending = store.records.pending {
            let elapsed = max(0, now.timeIntervalSince(pending.started))
            return .init(
                state: .unknown,
                detail: "\(pending.name) · awaiting RunPod confirmation",
                rate: pending.rate,
                spent: elapsed * pending.rate / 3600,
                boundedEstimate: true,
                cap: pending.cap,
                started: pending.started
            )
        }
        if rental.mayBeBilling { return renderPresentation(at: now) }
        if gpu.hasRunningPod || gpu.isStopping { return trainingPresentation(at: now) }
        if isStarting { return .init(state: .preparing, detail: "Confirming the quoted rental") }
        if gpu.pod?.status == "EXITED" || gpu.pod?.status == "ERROR" { return trainingPresentation(at: now) }
        if rental.receipt?.stopped == true { return renderPresentation(at: now) }
        if let disk = store.records.discovered.last(where: { $0.pod.status == "EXITED" }) {
            return .init(state: .stopped, detail: "Recovered storage · check disk price in RunPod", podID: disk.pod.id)
        }
        if let disk = gpu.keptPods.last {
            return .init(
                state: .stopped,
                detail: gpu.keptStorageCost(disk),
                podID: disk.pod.id,
                spent: disk.accruedGPUCostUSD,
                boundedEstimate: disk.unconfirmedSpendReserve > 0
            )
        }
        if store.failure != nil || problem != nil { return .init(
            state: .unknown,
            detail: "Check status in Compute"
        ) }
        if gpu.provider != nil, !gpu.demoMode, gpu.reconciledAccount != gpu.runpodKeyFingerprint {
            return .init(state: .unknown, detail: "awaiting RunPod account check")
        }
        let waiting = jobs.records.filter { $0.state == .waiting }
        if let first = waiting.first {
            return .init(state: .queued, detail: "\(first.title) · \(first.originName) · \(waiting.count) waiting")
        }
        return .init(state: .none, detail: "serverless billed separately")
    }

    var unlistedRecovery: [RecoveredLease] {
        store.records.discovered.filter { lease in
            lease.pod.mayBeBilling && (lease.account != gpu.runpodKeyFingerprint
                || !gpu.strayPods.contains { $0.id == lease.pod.id })
        }
    }

    private func trainingPresentation(at now: Date) -> ComputePresentation {
        let pod = gpu.pod
        let report = gpu.watchdogStatus
        let idle = report?.idleMinutes ?? gpu.idleMinutes
        var receipt = ComputePresentation(
            state: .unknown, detail: "billing may continue",
            gpuName: pod?.gpu.id ?? gpu.saved?.trainer, podID: pod?.id,
            rate: gpu.saved?.hourlyRate, spent: gpu.elapsedCost, boundedEstimate: gpu.unconfirmedSpendReserve > 0,
            cap: effectiveTrainingCap(report),
            started: gpu.saved?.started, agentAt: gpu.lastServiceReportAt ?? gpu.saved?.lastServiceReportAt,
            providerAt: gpu.saved?.offlineGPUCharges?.firstStoppedAt ?? gpu.saved?.lastObservedRunningAt,
            idlePolicy: gpu.keepsRunningWhenIdle ? "Keep running when idle" : "After \(idle) min with nothing to do",
            protection: gpu.watchdogProtection.summary
        )
        if pod?.status == "EXITED", let saved = gpu.saved {
            receipt.state = .stopped
            receipt.detail = gpu.keptStorageCost(saved)
            receipt.spent = saved.accruedGPUCostUSD
            receipt.protection = nil
        } else if gpu.isStopping || report?.isStoppingOrTriggered == true {
            receipt.state = .stopping
            receipt.detail = "waiting for RunPod to confirm"
        } else if gpu.saved?.stopAwaitingReadback == true {
            receipt.detail = "stop unconfirmed · billing may continue"
        } else if gpu.refreshFailureMessage == nil, gpu.lastServiceReportAt == nil,
                  gpu.agentReadyAt == nil, gpu.saved?.started.timeIntervalSince(now) ?? 0 > -60 {
            receipt.state = .preparing
            receipt.detail = "billing during startup"
        } else if let contact = gpu.lastServiceReportAt,
                  now.timeIntervalSince(contact) <= Double(GPUWorkspace.monitorIntervalSeconds * 3),
                  gpu.refreshFailureMessage == nil, let services = gpu.serviceInventory {
            if let active = services.first(where: { $0.hasGPUWork }) {
                receipt.state = .running
                receipt.detail = GPUWorkspace.serviceTitles[active.name] ?? active.name
                if let job = jobs.records.last(where: { $0.podID == pod?.id && $0.remoteID == active.runID }) {
                    receipt.detail += " · " + job.originName
                }
                if active.runID == gpu.runID, let point = gpu.points.last {
                    receipt.detail += " · step \(point.step)"
                    if let run = gpu.activeBudgetedRun, run.runID == active.runID, run.targetSteps > 0 {
                        receipt.detail += " of \(run.targetSteps)"
                    }
                }
            } else if let report, report.podID == pod?.id, gpu.watchdogSyncError == nil, !report.outputsUnsettled {
                receipt.state = .idle
                receipt.detail = report.keepRunningWhenIdle ? "kept running by preference"
                    : idleRemaining(minutes: idle, seconds: report.idleSeconds)
            }
        }
        return receipt
    }

    private func effectiveTrainingCap(_ report: PodWatchdogStatus?) -> Double? {
        let desired = gpu.desiredWatchdogPolicy?.budgetUSD ?? gpu.saved?.budget
        guard gpu.isProductionLease, report?.armed == true, report?.podID == gpu.pod?.id,
              let applied = report?.budgetUSD else { return desired }
        return min(desired ?? applied, applied)
    }

    private func renderPresentation(at now: Date) -> ComputePresentation {
        let record = rental.receipt
        let guardStatus = rental.lastGuardStatus
        let idle = record?.protection?.idleMinutes
        var receipt = ComputePresentation(
            state: .unknown, detail: "billing may continue", gpuName: record?.gpuID, podID: record?.id,
            rate: rental.hourlyRate, spent: record?.observedSpendUSD,
            cap: record?.protection.map { policy in
                record?.id.map { rental.effectiveSpendingLimit(for: $0, policy: policy) } ?? policy.spendingLimitUSD
            },
            started: record?.protection?.startsAt,
            agentAt: record?.lastAgentAt ?? guardStatus
                .map { Date(timeIntervalSince1970: Double($0.observedAtMilliseconds) / 1000) },
            providerAt: record?.lastProviderAt,
            idlePolicy: record?.protection?.keepsRunningWhenIdle == true
                ? "Keep running when idle" : idle.map { "After \($0) min with nothing to do" },
            protection: rental.protectionSummary
        )
        if record?.stopped == true {
            receipt.state = .stopped
            receipt.detail = renderStorageCost
            receipt.protection = nil
        } else if rental.stopRequested || guardStatus?.watchdog?.isStoppingOrTriggered == true {
            receipt.state = .stopping
            receipt.detail = "waiting for RunPod to confirm"
        } else if record?.stopAwaitingReadback == true {
            receipt.detail = "stop unconfirmed · billing may continue"
        } else if let at = receipt.agentAt, let guardStatus, guardStatus.podID == record?.id,
                  guardStatus.startsAtMilliseconds == record?.protection?.startsAtMilliseconds,
                  (-5 ... 20).contains(now.timeIntervalSince(at)) {
            switch guardStatus.activity {
            case "running":
                receipt.state = .running
                receipt.detail = "Rendering take"
                if let job = jobs.records.last(where: { $0.remoteID == guardStatus.runningPromptID
                        && $0.podID == record?.id
                }) {
                    receipt.detail += " · " + job.originName
                }
            case "idle":
                receipt.state = .idle
                receipt.detail = guardStatus.watchdog?
                    .keepRunningWhenIdle == true ? "kept running by preference" : idleRemaining(
                        minutes: guardStatus.idleMinutes,
                        seconds: guardStatus.watchdog?.idleSeconds ?? 0
                    )
            case "starting":
                receipt.state = .preparing
                receipt.detail = "billing during startup"
            default: break
            }
        } else if record?.id != nil, receipt.agentAt == nil, rental.problem == nil,
                  let started = receipt.started,
                  now.timeIntervalSince(started) < CockpitPodRental.guardStartupAllowance {
            receipt.state = .preparing
            receipt.detail = "billing during startup"
        }
        return receipt
    }

    var renderStorageCost: String {
        if rental.receipt?.temporaryOutputs == true {
            return rental.receipt?.stopped == true ? "No saved disk" : "Only downloaded files survive a stop"
        }
        guard let size = rental.receipt?.outputDiskGB else {
            return "Output disk retained · check storage price in RunPod"
        }
        let daily = Double(size) * GPUWorkspace.stoppedPodDiskUSDPerGBMonth / 30
        return "\(size) GB output disk · about \(StudioMoney.format(daily))/day"
    }

    private func idleRemaining(minutes: Int, seconds: Double) -> String {
        "idle limit in \(max(0, Int(ceil(Double(minutes) - seconds / 60)))) min"
    }
}
