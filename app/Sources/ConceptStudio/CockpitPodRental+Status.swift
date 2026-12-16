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

    var temporaryOutputsAtRisk: [String] {
        receipt?.temporaryOutputs == true ? uncollectedOutputs : []
    }

    var stopImpact: String {
        guard receipt?.temporaryOutputs == true else {
            return "Rendered outputs stay on the pod’s disk. Storage charges continue."
        }
        let pending = temporaryOutputsAtRisk
        return "Stopping erases files still on the pod. Only downloaded files are safe."
            + (pending.isEmpty ? "" : "\n\nStill on the pod\n" + pending.joined(separator: "\n"))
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
        let approved = ltxTemplate.flatMap { $0.trimmedImage == current.image ? $0 : nil }
        try save(Receipt(
            name: name,
            account: account,
            gpuID: current.gpu.id ?? "",
            approvedRate: current.cost,
            id: current.id,
            stopped: !current.mayBeBilling,
            outputDiskGB: current.mounts?.persistent?.size ?? 0,
            templateID: approved?.trimmedTemplateID,
            expectedImage: approved?.trimmedImage
        ))
    }

    func verifiedOffer(
        _ approval: CockpitRentalApproval,
        provider: RunPodProvider,
        stoppedPod: RentedPod? = nil
    ) async throws -> GPUOffer {
        try await verifiedOfferForProfile(approval, provider: provider, stoppedPod: stoppedPod)
    }

    func targetTemplateForOffers() throws -> (
        profile: CockpitRentalProfile, templateID: String, expectedImage: String?
    ) {
        if let stopped = receipt, stopped.stopped {
            let profile = stopped.resolvedProfile
            if profile == .ltxOnly {
                let approved = try verifiedApprovedLTXTemplate(for: stopped, stoppedPod: nil)
                return (profile, approved.templateID, approved.expectedImage)
            }
            return (profile, stopped.resolvedTemplateID, nil)
        }
        let target = try CockpitPodInventory.targetTemplate(for: rentalProfile, ltxTemplate: ltxTemplate)
        return (rentalProfile, target.templateID, target.expectedImage)
    }

    private func verifiedApprovedLTXTemplate(
        for stopped: Receipt,
        stoppedPod: RentedPod?
    ) throws -> (templateID: String, expectedImage: String) {
        let target = try CockpitPodInventory.targetTemplate(for: .ltxOnly, ltxTemplate: ltxTemplate)
        guard let expectedImage = target.expectedImage else {
            throw StudioError.message("LTX-2.5-only managed rentals require an approved immutable image digest.")
        }
        guard stopped.templateID == target.templateID, stopped.expectedImage == expectedImage else {
            throw StudioError.message(
                "This stopped pod does not match the approved concept-studio-render template and image digest. "
                    + "Remove it before renting a new LTX-2.5 pod."
            )
        }
        if let stoppedPod, stoppedPod.image?.trimmingCharacters(in: .whitespacesAndNewlines) != expectedImage {
            throw StudioError.message(
                "RunPod reports a different or missing image on this stopped pod than the approved "
                    + "concept-studio-render digest. Remove it before renting a new LTX-2.5 pod."
            )
        }
        return (target.templateID, expectedImage)
    }

    func verifiedOfferForProfile(
        _ approval: CockpitRentalApproval,
        provider: RunPodProvider,
        stoppedPod: RentedPod? = nil
    ) async throws -> GPUOffer {
        let quoted = approval.offer
        let templateID: String
        let expectedImage: String?
        if let stopped = receipt, stopped.stopped {
            guard approval.profile.usesGuardedRenderImage == stopped.resolvedProfile.usesGuardedRenderImage else {
                throw StudioError.message(
                    "This stopped pod uses the \(stopped.resolvedProfile.podTitle) template. "
                        + "Remove it before switching to \(approval.profile.title)."
                )
            }
            if approval.profile == .ltxOnly {
                let approved = try verifiedApprovedLTXTemplate(for: stopped, stoppedPod: stoppedPod)
                templateID = approved.templateID
                expectedImage = approved.expectedImage
            } else {
                templateID = stopped.resolvedTemplateID
                expectedImage = nil
            }
        } else {
            let target = try CockpitPodInventory.targetTemplate(for: approval.profile, ltxTemplate: ltxTemplate)
            templateID = target.templateID
            expectedImage = target.expectedImage
        }
        let available = try await provider.cockpitInventory(
            for: approval.profile, templateID: templateID, expectedImage: expectedImage
        )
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
            _ = try CockpitPodProtection.ltxOnlyBoot(template: available.template, expectedImage: expectedImage)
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
                + "later, or review removal of this pod and rent a new one."
        )
    }
}
