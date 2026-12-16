import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Comfy's reported execution interval excludes rental startup, idle time and local delivery.
struct ShotRenderEstimate {
    let samples: Int
    let seconds: ClosedRange<Double>
    let dollars: ClosedRange<Double>

    @MainActor static func current(
        takes: [TakeRecord],
        plan: ShotPlan,
        shot: Shot,
        scene: PrevisScene,
        project: ProductionProject,
        rental: CockpitPodRental
    ) -> Self? {
        guard shot.model == .h3, let lease = rental.renderLease, let graph = try? ShotPlan.graph() else { return nil }
        let needsContext = plan.routes.contains { $0.method == .refpack || $0.wornBy != nil }
        let context: (scene: PrevisScene, references: ShotReferenceMap?)?
        if needsContext {
            guard let resolved = try? project.renderContext(scene: scene, shot: shot, plan: plan) else { return nil }
            context = resolved
        } else {
            context = nil
        }
        let wardrobe: [ShotWardrobe]
        if plan.routes.contains(where: { $0.wornBy != nil }) {
            guard let prompt = try? plan.renderPrompt(for: shot) else { return nil }
            wardrobe = project.wardrobe(for: plan, prompt: prompt, references: context?.references)
        } else {
            wardrobe = []
        }
        return comparable(
            takes: takes,
            plan: plan.resolvingBlocking(for: shot, in: scene),
            shot: shot,
            sceneRevision: scene.revision,
            podID: lease.id,
            leaseStart: lease.start,
            rate: lease.rate,
            graph: graph,
            wardrobe: wardrobe,
            referenceMap: context?.references
        )
    }

    static func comparable(
        takes: [TakeRecord], plan: ShotPlan, shot: Shot, sceneRevision: Int,
        podID: String, leaseStart: Date, rate: Double, graph: H3CockpitGraph,
        wardrobe: [ShotWardrobe] = [], referenceMap: ShotReferenceMap? = nil
    ) -> Self? {
        let intervals = takes.compactMap { take -> Double? in
            let written = take.request.promptRewriteFailed == false ? ShotPromptWriter.Written(
                prompts: take.request.beats.map(\.text), sections: take.request.referenceSections
            ) : nil
            guard take.execution.state == .done, take.execution.podID == podID,
                  take.sceneRevision == sceneRevision, take.request.routes == plan.routes,
                  written == nil || take.request.reviewedPrompt == plan.shotText(for: shot),
                  let start = take.execution.remoteStartedAt,
                  let finish = take.execution.remoteFinishedAt, start >= leaseStart, finish > start,
                  var draft = try? plan.request(
                      for: shot,
                      id: take.id,
                      seed: take.request.seed,
                      inputs: take.inputs,
                      graph: graph,
                      wardrobe: wardrobe,
                      written: written,
                      referenceMap: referenceMap
                  ),
                  draft.branches == take.request.branches, draft.expectedFrameCount == take.request.expectedFrameCount
            else { return nil }
            // Staging substitutes server-side names at these sockets. The resolved asset, build, weight
            // and influence above must match. Compare every other effective setting in the submitted graph.
            var ignore = Set(take.inputs.compactMap { $0.socket?.fieldID })
            if take.inputs.contains(where: { $0.role == "adapter" }) { ignore.insert(CockpitLoRAValues.text.fieldID) }
            func normalized(_ request: TakeRequest) throws -> [String: JSONValue] {
                let values = request.controls.filter { !ignore.contains($0.key) }
                return try JSONDecoder().decode([String: JSONValue].self, from: JSONEncoder().encode(values))
            }
            guard let resolved = try? draft.draft(forGPU: take.execution.hardware) else { return nil }
            draft.graph = resolved.nodes
            guard let expected = try? normalized(draft), let submitted = try? normalized(take.request),
                  expected == submitted else { return nil }
            return finish.timeIntervalSince(start)
        }
        return measured(intervals: intervals, rate: rate)
    }

    static func measured(intervals: [Double], rate: Double) -> Self? {
        guard let low = intervals.min(), let high = intervals.max(), low > 0, high.isFinite,
              rate.isFinite, rate > 0 else { return nil }
        return Self(
            samples: intervals.count,
            seconds: low ... high,
            dollars: (low * rate / 3600) ... (high * rate / 3600)
        )
    }

    static func coldBasis(rates: [Double], requestedCap: Double) -> String {
        let price: String
        if let low = rates.min(), let high = rates.max() {
            let range = low == high ? StudioMoney.perHour(low) : StudioMoney.format(low) + "–" + StudioMoney
                .perHour(high)
            price = "Last available GPU quote " + range
        } else { price = "Hourly price awaiting quote" }
        return price + " · Requested ceiling " + StudioMoney.format(requestedCap)
            + " · Render duration not measured · Startup and storage separate"
    }

    var price: String {
        let low = StudioMoney.format(dollars.lowerBound), high = StudioMoney.format(dollars.upperBound)
        return low == high ? low : low + "–" + high
    }

    var description: String {
        description(for: "this take", sample: samples == 1 ? "take" : "takes")
    }

    func description(for work: String, sample: String) -> String {
        let time = Int(ceil(seconds.lowerBound / 60)) ... Int(ceil(seconds.upperBound / 60))
        let lower = String(time.lowerBound)
        let minutes = time.lowerBound == time.upperBound ? lower : lower + "–" + String(time.upperBound)
        return "About \(minutes) min · \(price) for \(work), based on "
            + "\(samples) comparable \(sample) on this lease."
    }
}
