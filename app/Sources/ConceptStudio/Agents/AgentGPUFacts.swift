import ConceptCore
import Foundation
import PrevisCore

/// The two cards an H3 shot can render on. Memory decides whether the smaller one can.
enum H3Card: String, CaseIterable {
    case rtx5090 = "RTX 5090", pro6000 = "RTX PRO 6000"

    init(named name: String) throws {
        guard let card = Self.allCases.first(where: { $0.rawValue.caseInsensitiveCompare(name) == .orderedSame }) else {
            throw StudioError.message(
                "Choose a GPU this shot can use: \(Self.allCases.map(\.rawValue).joined(separator: " or "))."
            )
        }
        self = card
    }
}

extension JobGPU {
    static let unmeasured = "Nobody has measured this work on this GPU."
}

/// The facts an AI app chooses a GPU by. Prices and stock come from RunPod now, speeds from what was measured.
@MainActor extension StudioSession {
    func takeGPUs(_ take: AgentTake, offer: RenderOffer, film: ProductionProject) async -> [JobGPU] {
        guard take.shot.model == .h3, !take.plan.usesSolar else {
            let note = offer.variant.solarMode?.measuredSpeed ?? lastRun(take, on: offer.variant, film: film)
            return await [serverlessGPU(
                offer.variant, seconds: nil, note: note, cannot: nil, most: offer.price.maximumExecutionCost
            )]
        }
        var automatic = take.plan
        automatic.serverlessQuality = .automatic
        var result: [JobGPU] = []
        do {
            let fit = try NativeH3Shot.check(shot: take.shot, plan: automatic, project: film)
            let route = ServerlessRenderRoute.nativeH3
            let price = ServerlessPost.Price(
                hourlyRate: route.maximumRate, seconds: fit.limit, account: offer.account
            )
            await result.append(serverlessGPU(
                route, seconds: fit.referenceSeconds, note: "Worked out from measured takes of 5 to 15 seconds on a "
                    + "worker that has the model ready. A first take can need several extra minutes.",
                cannot: nil, most: price.maximumExecutionCost
            ))
        } catch {
            await result.append(serverlessGPU(
                .nativeH3, seconds: nil, note: JobGPU.unmeasured, cannot: error.text, most: nil
            ))
        }
        let large = ServerlessRenderRoute.h3(take.plan.h3Variant)
        let price = ServerlessPost.Price(
            hourlyRate: large.maximumRate, seconds: offer.renderLimit ?? large.timeout, account: offer.account
        )
        await result.append(serverlessGPU(
            large, seconds: nil, note: lastRun(take, on: large, film: film), cannot: nil,
            most: price.maximumExecutionCost
        ))
        return result
    }

    private func lastRun(_ take: AgentTake, on route: ServerlessRenderRoute, film: ProductionProject) -> String {
        let takes = (try? film.takes(sceneID: take.scene.id, shotID: take.shot.id)) ?? []
        guard let milliseconds = takes.last(where: {
            (try? $0.serverlessVariant) == route && $0.cost.serverlessExecutionMS != nil
        })?.cost.serverlessExecutionMS else { return JobGPU.unmeasured }
        return "This shot’s last take on it ran for \(milliseconds / 1000) seconds. Its settings may have differed."
    }

    func serverlessGPU(
        _ route: ServerlessRenderRoute, seconds: Int?, note: String, cannot: String?, most: Double?
    ) async -> JobGPU {
        var cards: [RunPodServerless.GPU] = []
        if let provider = gpu.provider as? RunPodProvider {
            cards = await (try? RunPodServerless(key: provider.key, transport: provider.transport).gpus()) ?? []
        }
        // The dearest card of the pool, as in the price.
        let card = cards.filter { $0.pool == route.pool }.max { ($0.price ?? 0) < ($1.price ?? 0) }
        return JobGPU(
            gpu: route.card, memoryGB: card?.memory, usdPerHour: card?.price, stock: card?.stock?.word,
            cannot: cannot, secondsExpected: seconds, speedNote: note, mostUSD: most
        )
    }
}

extension GPUStock {
    var word: String {
        switch self {
        case .high: "high"
        case .medium: "medium"
        case .low: "low"
        case .none: "none"
        }
    }
}

extension ServerlessRenderRoute {
    /// The graphics card its workers have.
    var card: String {
        switch pool {
        case "ADA_24": "RTX 4090"
        case "ADA_32_PRO": H3Card.rtx5090.rawValue
        default: H3Card.pro6000.rawValue
        }
    }
}
