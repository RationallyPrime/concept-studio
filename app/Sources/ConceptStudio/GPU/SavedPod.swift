import CryptoKit
import Foundation

struct SavedPod: Codable {
    struct OfflineGPUCharges: Codable, Equatable {
        let lastRunningAt: Date
        let firstStoppedAt: Date
        let costAtLastObservation: Double
        let previousReserve: Double
        let hourlyRate: Double
    }

    var pod: RentedPod
    var started: Date
    var accruedGPUCostUSD = 0.0
    var lastObservedGPUCostUSD: Double?
    var lastObservedRunningAt: Date?
    var offlineGPUCharges: OfflineGPUCharges?
    var unconfirmedSpendReserve = 0.0
    var approvedHourlyRate: Double?
    var hourlyRate: Double
    var budget: Double
    var templateID: String?
    var trainer: String
    var rentsCaptionServer = false
    var runID: String
    var resumeUnconfirmed: Bool?
    var stopAwaitingReadback: Bool?
    var runpodKey = ""
    var idleMinutes = 15
    var keepsRunningWhenIdle = false
    var agentReadyAt: Date?
    var lastServiceReportAt: Date?
    var volumeID = ""
    /// True when RunPod erases this pod's files as it stops; nil or false for a pod rented with its own disk.
    var temporaryStorage: Bool?
    var agentSecret = ""
    var hubTokenOnPod = true
    var cloud: GPUCloud?
    var podWatchdogSelfStopArmed = false
    var adoptedPendingWatchdogReconcile = false
    var adoptedOutputsUnsettled = false
    var adoptedRunStopAtUSD: Double?
    var managedWatchdogRunID: String?
    var lastWatchdogTrigger: PodWatchdogTrigger?
    var networkVolume: GPUVolume?
    var storage: AgentStorageUsage?
    var points: [TrainingPoint] = []
    var result: TrainingResult?
    var run: TrainingRun?
    var generation: GeneratedComparison?
    /// The AI app's training job this GPU was rented for. Its budget is settled when RunPod confirms the stop.
    var agentJob: UUID?
}

extension SavedPod {
    static func fingerprint(_ key: String) -> String {
        key.isEmpty ? "" : SHA256.hash(data: Data(key.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        pod = try values.decode(RentedPod.self, forKey: .pod)
        started = try values.decode(Date.self, forKey: .started)
        accruedGPUCostUSD = try values.decodeIfPresent(Double.self, forKey: .accruedGPUCostUSD) ?? 0
        lastObservedGPUCostUSD = try values.decodeIfPresent(Double.self, forKey: .lastObservedGPUCostUSD)
        lastObservedRunningAt = try values.decodeIfPresent(Date.self, forKey: .lastObservedRunningAt)
        offlineGPUCharges = try values.decodeIfPresent(OfflineGPUCharges.self, forKey: .offlineGPUCharges)
        unconfirmedSpendReserve = try values.decodeIfPresent(Double.self, forKey: .unconfirmedSpendReserve) ?? 0
        hourlyRate = try values.decode(Double.self, forKey: .hourlyRate)
        approvedHourlyRate = try values.decodeIfPresent(Double.self, forKey: .approvedHourlyRate)
        budget = try values.decode(Double.self, forKey: .budget)
        trainer = try values.decode(String.self, forKey: .trainer)
        templateID = try values.decodeIfPresent(String.self, forKey: .templateID)
        rentsCaptionServer = try values.decodeIfPresent(Bool.self, forKey: .rentsCaptionServer) ?? false
        runID = try values.decode(String.self, forKey: .runID)
        let rawIdle = try values.decodeIfPresent(Int.self, forKey: .idleMinutes) ?? 15
        idleMinutes = GPUWorkspace.normalizedIdleMinutes(rawIdle)
        keepsRunningWhenIdle = try values.decodeIfPresent(Bool.self, forKey: .keepsRunningWhenIdle) ?? false
        agentReadyAt = try values.decodeIfPresent(Date.self, forKey: .agentReadyAt)
        lastServiceReportAt = try values.decodeIfPresent(Date.self, forKey: .lastServiceReportAt)
        volumeID = try values.decodeIfPresent(String.self, forKey: .volumeID) ?? ""
        temporaryStorage = try values.decodeIfPresent(Bool.self, forKey: .temporaryStorage)
        agentSecret = try values.decodeIfPresent(String.self, forKey: .agentSecret) ?? ""
        hubTokenOnPod = try values.decodeIfPresent(Bool.self, forKey: .hubTokenOnPod) ?? true
        cloud = try values.decodeIfPresent(String.self, forKey: .cloud).flatMap { GPUCloud(rawValue: $0.uppercased()) }
        podWatchdogSelfStopArmed = try values.decodeIfPresent(Bool.self, forKey: .podWatchdogSelfStopArmed) ?? false
        adoptedPendingWatchdogReconcile = try values.decodeIfPresent(
            Bool.self, forKey: .adoptedPendingWatchdogReconcile
        ) ?? false
        adoptedOutputsUnsettled = try values.decodeIfPresent(Bool.self, forKey: .adoptedOutputsUnsettled) ?? false
        adoptedRunStopAtUSD = try values.decodeIfPresent(Double.self, forKey: .adoptedRunStopAtUSD)
        managedWatchdogRunID = try values.decodeIfPresent(String.self, forKey: .managedWatchdogRunID)
        lastWatchdogTrigger = try values.decodeIfPresent(PodWatchdogTrigger.self, forKey: .lastWatchdogTrigger)
        resumeUnconfirmed = try values.decodeIfPresent(Bool.self, forKey: .resumeUnconfirmed)
        stopAwaitingReadback = try values.decodeIfPresent(Bool.self, forKey: .stopAwaitingReadback)
        runpodKey = try values.decodeIfPresent(String.self, forKey: .runpodKey) ?? ""
        networkVolume = try values.decodeIfPresent(GPUVolume.self, forKey: .networkVolume)
        storage = try values.decodeIfPresent(AgentStorageUsage.self, forKey: .storage)
        points = try values.decodeIfPresent([TrainingPoint].self, forKey: .points) ?? []
        result = try values.decodeIfPresent(TrainingResult.self, forKey: .result)
        run = try values.decodeIfPresent(TrainingRun.self, forKey: .run)
        generation = try values.decodeIfPresent(GeneratedComparison.self, forKey: .generation)
        agentJob = try values.decodeIfPresent(UUID.self, forKey: .agentJob)
        if !runID.isEmpty, !RunArtifacts.validRunID(runID) { runID = "" }
        if let result, !RunArtifacts.validRunID(result.runID) { self.result = nil }
        if let run, !RunArtifacts.validRunID(run.runID) { self.run = nil }
        if let generation, !RunArtifacts.validRunID(generation.runID)
            || !RunArtifacts.validRunID(generation.sourceRunID) { self.generation = nil }
    }
}
