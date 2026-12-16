import Foundation

extension ComputeService {
    var interruptedBuild: ComputeJob? {
        buildingServerless ? nil : jobs.records.first(where: \.isPendingRefPack)
    }

    var unconfirmedBuildStop: String? {
        interruptedBuild?.detail
    }

    func acknowledgeBuild(_ row: ComputeJob) throws {
        guard interruptedBuild == row else { throw CancellationError() }
        try jobs.update(row.id, state: .failed, detail: "Interrupted RefPack. You checked RunPod. No pack recovered.")
    }
}

extension StudioSession {
    func acknowledgeInterruptedBuild(_ row: ComputeJob, warning: String? = nil) async -> Bool {
        guard await ask(.checkRefPackStop(warning ?? row.detail)) == .confirm else { return false }
        do { try compute.acknowledgeBuild(row) } catch {
            errorMessage = Self.describe(error)
            return false
        }
        return true
    }

    func checkInterruptedBuild(_ row: ComputeJob, stop: Bool) async throws {
        guard row == compute.interruptedBuild else { return }
        guard let id = row.remoteID, let provider = gpu.provider as? RunPodProvider,
              let endpoint = gpu.savedRefPackEndpoint, endpoint.queueURL == row.externalEndpoint else {
            guard !stop, await acknowledgeInterruptedBuild(row) else { throw StudioError.message(row.detail) }
            return
        }
        let client = RunPodServerless(key: provider.key, transport: provider.transport)
        if stop { _ = try await client.cancel(id, on: endpoint) }
        guard let status = try await client.statusIfPresent(of: id, on: endpoint) else {
            guard row == compute.interruptedBuild else { return }
            let warning = "RunPod no longer lists job \(id). Charges may apply. Check that it has stopped in RunPod."
            guard !stop, await acknowledgeInterruptedBuild(row, warning: warning) else {
                throw StudioError.message(warning + " Choose Check job to confirm.")
            }
            return
        }
        guard row == compute.interruptedBuild else { return }
        guard status.isTerminal else { throw StudioError.message(row.detail) }
        try compute.jobs.update(
            row.id, state: .failed,
            detail: status.error ?? "RunPod job \(id) ended. The interrupted RefPack stream cannot resume. Build again."
        )
    }
}
