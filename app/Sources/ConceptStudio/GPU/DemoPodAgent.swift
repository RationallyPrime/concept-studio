import ConceptCore
import CryptoKit
import Foundation

actor DemoPodAgent: PodAgent {
    func gpus() -> [AgentGPU] {
        (0 ..< count).map { AgentGPU(index: $0, name: "Simulated 96 GB GPU", memoryTotalMiB: 97887) }
    }

    let count: Int
    private var states: [String: String] = [:]
    private var runIDs: [String: String] = [:]
    private var ticks = 0
    private let lora = Data("demo LoRA weights".utf8)
    private var watchdog = PodWatchdogStatus.disarmed

    init(count: Int) {
        self.count = count
    }

    func health() -> AgentHealth {
        AgentHealth(watchdog: true, renewableOutputHold: true, scopedBudgets: true)
    }

    func watchdogStatus() -> PodWatchdogStatus {
        watchdog
    }

    func configureWatchdog(_ request: PodWatchdogRequest) -> PodWatchdogStatus {
        guard request.enabled else {
            watchdog = .disarmed
            return watchdog
        }
        if !request.preservesRunCeiling, request.runStopAtUSD == nil, let id = request.runBudgetID,
           id != watchdog.runBudgetID { return watchdog }
        if let claim = request.runClaim, claim.previousRunID != watchdog.runBudgetID { return watchdog }
        if !request.preservesRunCeiling, request.runClaim == nil, request.runStopAtUSD != nil,
           watchdog.runStopAtUSD != nil, request.runBudgetID != watchdog.runBudgetID { return watchdog }
        let spent = max(watchdog.estimatedSpentUSD, request.spentBeforeArmUSD ?? 0)
        let requested = request.budgetUSD ?? watchdog.rentalBudgetUSD ?? 0
        let rental = request.allowRentalBudgetIncrease ? requested : min(
            watchdog.rentalBudgetUSD ?? requested,
            requested
        )
        let runCeiling = request.preservesRunCeiling ? watchdog.runStopAtUSD : request.runStopAtUSD
        let budget = min(rental, runCeiling ?? rental)
        watchdog = PodWatchdogStatus(
            armed: true,
            state: "armed",
            budgetUSD: budget,
            rentalBudgetUSD: rental,
            runStopAtUSD: runCeiling,
            runBudgetID: request.preservesRunCeiling ? watchdog
                .runBudgetID : (runCeiling == nil ? nil : request.runBudgetID),
            spentBeforeArmUSD: request.spentBeforeArmUSD ?? watchdog.spentBeforeArmUSD,
            hourlyRateUSD: request.hourlyRateUSD ?? watchdog.hourlyRateUSD,
            estimatedSpentUSD: spent,
            remainingUSD: max(0, budget - spent),
            idleSeconds: request.resetIdle == true ? 0 : watchdog.idleSeconds,
            idleMinutes: request.idleMinutes ?? watchdog.idleMinutes ?? 15,
            keepRunningWhenIdle: request.keepRunningWhenIdle ?? watchdog.keepRunningWhenIdle,
            outputsUnsettled: request.outputsUnsettled ?? watchdog.outputsUnsettled,
            renewOutputHold: request.renewOutputHold == true,
            podID: request.podID ?? watchdog.podID,
            canSelfStopPod: false
        )
        return watchdog
    }

    func disarmWatchdog() -> PodWatchdogStatus {
        watchdog = .disarmed
        return watchdog
    }

    func storageUsage() -> AgentStorageUsage {
        AgentStorageUsage(
            totalBytes: 100_000_000_000,
            usedBytes: 25_000_000_000,
            freeBytes: 75_000_000_000,
            datasetsBytes: 2_000_000_000,
            reclaimableDatasetBytes: 0
        )
    }

    func plan() -> TrainingPlan {
        TrainingPlan(
            mode: count == 1 ? "sequential" : "concurrent",
            caption: .init(gpus: [0]),
            train: .init(gpus: count == 1 ? [0] : Array(1 ..< count))
        )
    }

    func services() -> [AgentService] {
        GPUWorkspace.serviceTitles.keys.sorted().map {
            AgentService(name: $0, state: states[$0] ?? "idle", groupAlive: false, runID: runIDs[$0], available: true)
        }
    }

    func start(_ service: String, gpus: [Int], params: JSONObject) {
        states[service] = ["pull-dataset", "push-lora", "cleanup-datasets"].contains(service) ? "exited" : "running"
        runIDs[service] = params["run_id"]?.stringValue
        if service.hasPrefix("trainer-") { ticks = 0 }
    }

    func stop(_ service: String) {
        states[service] = "stopped"
    }

    func runLog(runID: String) -> String {
        let trainer = states.first { $0.key.hasPrefix("trainer-") }
        return "Demo · \(runID): \(trainer?.value ?? "idle")\nNo cloud GPU is being billed."
    }

    func latest(runID: String) -> TrainingPoint? {
        guard states.contains(where: { $0.key.hasPrefix("trainer-") && $0.value == "running" }) else { return nil }
        ticks += 1
        if ticks >= 8 {
            for name in states.keys where name.hasPrefix("trainer-") {
                states[name] = "exited"
            }
        }
        return TrainingPoint(step: ticks * 25, loss: 1 / Double(ticks + 1))
    }

    func history(runID: String) -> [TrainingPoint] {
        (0 ..< ticks).map { TrainingPoint(step: ($0 + 1) * 25, loss: 1 / Double($0 + 2)) }
    }

    func runFiles(runID: String) -> [RunFile] {
        let digest = SHA256.hash(data: lora).map { String(format: "%02x", $0) }.joined()
        return [RunFile(path: "\(runID)/\(runID).safetensors", size: lora.count, sha256: digest, modifiedAt: Date())]
    }

    func download(runID: String, path: String, to destination: URL) throws {
        try lora.write(to: destination)
    }
}
