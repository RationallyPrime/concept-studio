import ConceptCore
import Foundation

/// A repair or finish can use only the render lease on which its capabilities and price were reviewed.
struct ProductionOperationQuote: Codable, Equatable {
    let podID: String
    let lease: UUID?
    /// The exact timestamp in the original lease receipt, independent of take JSON date encoding.
    var combinedStart: TimeInterval?
    let hourlyRate: Double
    let budget: Double
}

extension ProductionOperationQuote {
    @MainActor init?(rental: CockpitPodRental) {
        guard let lease = rental.renderLease, rental.readyForManagedRender(lease.endpoint),
              lease.rate.isFinite, lease.rate > 0 else { return nil }
        let cap: Double
        if let saved = rental.compute?.combinedRenderPod, saved.pod.id == lease.id {
            combinedStart = lease.start.timeIntervalSinceReferenceDate
            cap = lease.cap
        } else {
            guard lease.controlNonce != nil, let policy = rental.receipt?.protection else { return nil }
            cap = min(rental.spendingLimit, rental.effectiveSpendingLimit(for: lease.id, policy: policy))
        }
        guard cap.isFinite, cap > lease.spent else { return nil }
        podID = lease.id
        self.lease = lease.controlNonce
        hourlyRate = lease.rate
        budget = cap
    }

    var description: String {
        description(estimate: nil)
    }

    func description(estimate: ShotRenderEstimate?, forTakes: Bool = false) -> String {
        let duration = estimate.map { estimate in
            forTakes ? estimate.description(for: "each take", sample: estimate.samples == 1 ? "take" : "takes") :
                estimate.description(for: "this placement", sample: estimate.samples == 1 ? "finish" : "finishes")
        }
            ?? "Job duration is unmeasured."
        return "\(StudioMoney.perHour(hourlyRate)) on the current GPU. Total GPU spending ceiling "
            + "\(StudioMoney.format(budget)), including spend so far. " + duration + " Storage is separate."
    }
}

extension TakeRecord {
    var operationTitle: String? {
        if let pixelPromotion { return pixelPromotion.title }
        if isRefinement { return "Upscale and refine the original H3 latent" }
        return repair?.title ?? finish?.title ?? reveal.map { "Reveal at frame \($0.selected)" }
    }

    @MainActor func requireQuotedLease(_ rental: CockpitPodRental?) throws {
        guard operationTitle != nil else { return }
        guard let quote = cost.operationQuote, let rental, let current = ProductionOperationQuote(rental: rental),
              quote == current else {
            throw StudioError
                .message("The approved pod, price or ceiling changed. Review a fresh quote in the project.")
        }
    }

    func accepts(_ media: TakeMedia) -> Bool {
        if let repair { return repair.accepts(media) }
        if let finish { return finish.accepts(media) }
        if let pixelPromotion { return pixelPromotion.accepts(media) }
        if request.renderModel == .ltx25 {
            guard let canvas = ShotFrame.resolution(for: request) else { return false }
            return media.audioTracks == 1 && media.width == canvas.width && media.height == canvas.height
                && media.covers(request: request)
        }
        if isRefinement {
            guard let source = refinementSourceCanvas else { return false }
            return media.width > source.width && media.height > source.height
                && media.covers(request: request) && media.audioTracks == 1
        }
        if reveal != nil { return media.covers(request: request) }
        return !request.requiresContinuousMovie || media.covers(request: request)
    }
}

extension StudioSession {
    func queueProductionOperation(
        _ original: TakeRecord, sceneID: String, in project: ProductionProject,
        quote: ProductionOperationQuote, transport: URLSession = .shared
    ) async throws {
        try await queueOperations([original], sceneID: sceneID, in: project, quote: quote, transport: transport)
    }

    func queueTakeFinishes(
        sceneID: String, shotID: String, takeID: UUID, in project: ProductionProject,
        upscale: Bool, interpolate: Bool, quote: ProductionOperationQuote, transport: URLSession = .shared
    ) async throws {
        try project.requireWritableScene(sceneID)
        let records = try await project.freezeTakeFinishes(
            sceneID: sceneID, shotID: shotID, takeID: takeID, upscale: upscale, interpolate: interpolate
        )
        guard !records.isEmpty else { return }
        try await queueOperations(records, sceneID: sceneID, in: project, quote: quote, transport: transport) {
            try project.requireWritableScene(sceneID)
            try project.requireChosenTake(takeID, shotID: shotID, sceneID: sceneID)
        }
    }

    func queueOperations(
        _ originals: [TakeRecord], sceneID: String, in project: ProductionProject,
        quote: ProductionOperationQuote, transport: URLSession, validate: () throws -> Void = {}
    ) async throws {
        var takes = originals
        guard !demoMode, compute.store.failure == nil, takes.allSatisfy({ $0.operationTitle != nil }),
              let endpoint = compute.rental.renderLease?.endpoint else {
            throw StudioError.message("Review and approve a render pod in Compute first.")
        }
        let client = try CockpitComfyClient(baseURL: endpoint, session: transport)
        for index in takes.indices {
            if takes[index].ingredients != nil {
                try LTXIngredientsRecipe.requireScreenedEvidence()
            }
            if takes[index].pixelPromotion != nil || takes[index].request.ltxSingleStageDraft == true {
                try LTXPixelPromotion.requireScreenedEvidence()
            }
            takes[index].cost.operationQuote = quote
            takes[index].cost.quoteBasis = takes[index].cost.quoteBasis ?? quote.description
            try takes[index].requireQuotedLease(compute.rental)
            if compute.combinedRenderPod == nil || compute.gpu.serviceInventory?.first(where: { $0.name == "comfy" })?
                .activity == "idle" {
                try validate()
                try await client.checkProductionGraph(takes[index])
            }
        }
        try Task.checkCancellation()
        try validate()
        try takes.first?.requireQuotedLease(compute.rental)
        guard compute.jobs.permitsDispatch(quote.podID, nil) else {
            throw StudioError.message("Resolve the active rental in Compute before queueing.")
        }
        try compute.jobs.enqueueTakes(takes, sceneID: sceneID, in: project, budget: quote.budget)
        compute.jobs.ready()
    }
}
