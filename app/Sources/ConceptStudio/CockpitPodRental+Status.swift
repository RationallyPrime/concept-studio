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
    func rent(_ approval: CockpitRentalApproval) async {
        if let compute {
            await compute.renderStart(approval, resume: false)
        } else {
            await createRenderPod(approval)
        }
    }

    func resume(_ approval: CockpitRentalApproval) async {
        if let compute {
            await compute.renderStart(approval, resume: true)
        } else {
            await resumeRenderPod(approval)
        }
    }

    func showComputeProblem(_ message: String) {
        reportProblem(message, background: false)
    }

    func adopt(_ current: RentedPod, account: String) throws {
        guard receipt == nil, let name = current.name, name.hasPrefix(Self.namePrefix) else { return }
        try save(Receipt(
            name: name,
            account: account,
            gpuID: current.gpu.id ?? "",
            approvedRate: current.cost,
            id: current.id,
            stopped: !current.mayBeBilling
        ))
    }

    func verifiedOffer(_ approval: CockpitRentalApproval, provider: RunPodProvider) async throws -> GPUOffer {
        try await verifiedOfferForProfile(approval, provider: provider)
    }

    func targetTemplateForOffers() throws -> (profile: CockpitRentalProfile, templateID: String) {
        if let stopped = receipt, stopped.stopped {
            let profile = stopped.resolvedProfile
            return (profile, stopped.resolvedTemplateID)
        }
        let templateID = try CockpitPodInventory.templateID(for: rentalProfile, ltxTemplateID: ltxTemplateID)
        return (rentalProfile, templateID)
    }

    func verifiedOfferForProfile(_ approval: CockpitRentalApproval, provider: RunPodProvider) async throws -> GPUOffer {
        let quoted = approval.offer
        let templateID: String
        if let stopped = receipt, stopped.stopped {
            guard approval.profile.usesGuardedRenderImage == stopped.resolvedProfile.usesGuardedRenderImage else {
                throw StudioError.message(
                    "This stopped pod uses the \(stopped.resolvedProfile.podTitle) template. "
                        + "Remove it before switching to \(approval.profile.title)."
                )
            }
            templateID = stopped.resolvedTemplateID
        } else {
            templateID = try CockpitPodInventory.templateID(for: approval.profile, ltxTemplateID: ltxTemplateID)
        }
        let available = try await provider.cockpitInventory(for: approval.profile, templateID: templateID)
        replaceInventory(available)
        guard let current = available.offers.first(where: { $0.id == quoted.id }) else {
            throw StudioError.message("The selected GPU is no longer in stock. Choose another offer.")
        }
        guard compute == nil ? current.price <= quoted.price : current.price == quoted.price else {
            throw StudioError.message("The hourly rate changed. Review the updated price before continuing.")
        }
        switch approval.profile {
        case .h3Only:
            break
        case .h3AndLTX:
            _ = try CockpitPodProtection.ltxBoot(template: available.template)
        case .ltxOnly:
            _ = try CockpitPodProtection.ltxOnlyBoot(template: available.template)
        }
        return current
    }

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
