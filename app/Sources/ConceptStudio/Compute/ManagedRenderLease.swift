import Foundation

/// The current owner of rendering. A combined rental keeps its original training receipt.
struct ManagedRenderLease {
    let id: String
    let gpuID: String?
    let endpoint: URL
    let rate: Double
    let spent: Double
    let cap: Double
    let start: Date
    let controlNonce: UUID?
    var imageDigest: String?
    var componentVersions: [String: String]?
}

extension CockpitPodRental {
    var renderLease: ManagedRenderLease? {
        if let compute, let saved = compute.combinedRenderPod {
            let id = saved.pod.id
            return ManagedRenderLease(
                id: id, gpuID: saved.pod.gpu.id, endpoint: RunPodProvider.proxyURL(
                    podID: id,
                    port: CockpitPodInventory.port
                ),
                rate: saved.approvedHourlyRate ?? saved.hourlyRate, spent: compute.gpu.estimatedPodCost,
                cap: saved.budget, start: saved.started, controlNonce: nil,
                imageDigest: compute.gpu.verifiedPodImage?.components(separatedBy: "@").last,
                componentVersions: compute.gpu.serviceInventory?.first { $0.name == "comfy" }?.versions
            )
        }
        guard let receipt, let id = receipt.id, let policy = receipt.protection, let readyURL,
              !receipt.stopped, !stopRequested, receipt.stopAwaitingReadback != true else { return nil }
        return ManagedRenderLease(
            id: id, gpuID: receipt.gpuID, endpoint: readyURL, rate: receipt.approvedRate,
            spent: receipt.observedSpendUSD ?? 0, cap: policy.spendingLimitUSD, start: policy.startsAt,
            controlNonce: policy.controlNonce
        )
    }
}
