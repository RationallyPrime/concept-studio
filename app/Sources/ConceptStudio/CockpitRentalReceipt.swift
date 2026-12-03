import Foundation

struct CockpitRentalApproval {
    let offer: GPUOffer
    let spendingLimit: Double
    let idleMinutes: Int
}

extension CockpitPodRental {
    struct Receipt: Codable {
        let name: String
        let account: String
        let gpuID: String
        var approvedRate: Double
        var id: String?
        var stopped = false
        var connectOnReady = true
        var protection: CockpitPodProtection?
        var guardInstalled: Bool?
        var observedSpendUSD: Double?
        var idleSince: Date?
    }
}

extension CockpitPodRental.Receipt {
    mutating func accountForRunningTime(until now: Date) {
        guard let protection else { return }
        let elapsed = max(0, now.timeIntervalSince(protection.startsAt))
        observedSpendUSD = max(observedSpendUSD ?? 0, protection.minimumSpentUSD + elapsed * approvedRate / 3600)
    }
}
