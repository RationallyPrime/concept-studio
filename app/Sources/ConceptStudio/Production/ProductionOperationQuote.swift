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
        if ingredients != nil { return "Render with Ingredients" }
        if let pixelPromotion { return pixelPromotion.title }
        if isRefinement { return "Upscale and refine the original H3 latent" }
        return repair?.title ?? finish?.title ?? reveal.map { "Reveal at frame \($0.selected)" }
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
        if let canvas = request.solar?.canvas {
            return media.width == canvas.width && media.height == canvas.height && media.covers(request: request)
                && media.audioTracks == (origin == "sound" ? 1 : 0)
        }
        if reveal != nil { return media.covers(request: request) }
        return !request.requiresContinuousMovie || media.covers(request: request)
    }
}
