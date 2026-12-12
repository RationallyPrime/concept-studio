import ConceptCore
import Foundation

extension CockpitPodRental {
    static func hasSavedRental(_ preferences: UserDefaults) -> Bool {
        preferences.data(forKey: storageKey) != nil
    }

    var uncollectedOutputs: [String] {
        guard let id = receipt?.id else { return [] }
        return compute?.jobs.uncollectedOutputs(on: id) ?? []
    }

    static func validPodID(_ id: String) -> Bool {
        id.range(of: #"^[a-zA-Z0-9]+$"#, options: .regularExpression) != nil
    }

    static func retainsStoppedDisk(_ pod: RentedPod) -> Bool {
        pod.status == "EXITED" || pod.status == "ERROR"
    }

    /// RunPod's 409 refusal to stop a pod that is already stopped (`action "stop" is not valid for status "EXITED"`).
    static func stopRefusedForStoppedPod(_ error: any Error) -> Bool {
        error.localizedDescription.contains("is not valid for status")
    }

    /// RunPod rejected the start because the stopped pod's host machine has no GPU free: an explicit refusal, so
    /// the start was not accepted. A pod that still reads back stopped bills nothing, and the rental returns to
    /// stopped instead of waiting on a resume RunPod will not confirm. Transport failures and any other error keep
    /// the resume unconfirmed, since RunPod may have accepted it.
    func settleRefusedResume(
        of stopped: Receipt, id: String, provider: RunPodProvider, error: any Error
    ) async throws -> Never {
        guard let current = try? await provider.cockpitPod(id: id), Self.retainsStoppedDisk(current) else {
            throw error
        }
        try save(stopped)
        throw StudioError.message(
            "RunPod has no free GPU on this pod's machine, and a stopped pod can only start there. Try again "
                + "later, or remove this pod (its output disk is deleted) and rent a new one."
        )
    }
}
