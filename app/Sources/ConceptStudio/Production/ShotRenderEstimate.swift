import ConceptCore
import Foundation
import PrevisCore

/// Comfy's reported execution interval excludes rental startup, idle time and local delivery.
struct ShotRenderEstimate {
    let samples: Int
    let seconds: ClosedRange<Double>
    let dollars: ClosedRange<Double>

    @MainActor static func current(
        takes: [TakeRecord],
        plan: ShotPlan,
        shot: Shot,
        sceneRevision: Int,
        rental: CockpitPodRental
    ) -> Self? {
        guard rental.mayBeBilling, let receipt = rental.receipt, let podID = receipt.id,
              let start = receipt.protection?.startsAt, let graph = try? ShotPlan.graph() else { return nil }
        return comparable(
            takes: takes,
            plan: plan,
            shot: shot,
            sceneRevision: sceneRevision,
            podID: podID,
            leaseStart: start,
            rate: receipt.approvedRate,
            graph: graph
        )
    }

    static func comparable(
        takes: [TakeRecord], plan: ShotPlan, shot: Shot, sceneRevision: Int,
        podID: String, leaseStart: Date, rate: Double, graph: H3CockpitGraph
    ) -> Self? {
        let intervals = takes.compactMap { take -> Double? in
            guard take.execution.state == .done, take.execution.podID == podID,
                  take.sceneRevision == sceneRevision, take.request.recipeID == plan.recipeID,
                  take.request.routes == plan.routes, let start = take.execution.remoteStartedAt,
                  let finish = take.execution.remoteFinishedAt, start >= leaseStart, finish > start,
                  var draft = try? plan.request(
                      for: shot,
                      id: take.id,
                      seed: take.request.seed,
                      inputs: take.inputs,
                      graph: graph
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
        return measured(intervals: intervals, count: plan.takeCount, rate: rate)
    }

    static func measured(intervals: [Double], count: Int, rate: Double) -> Self? {
        guard let low = intervals.min(), let high = intervals.max(), low > 0, high.isFinite,
              rate.isFinite, rate > 0 else { return nil }
        let count = Double(count)
        return Self(
            samples: intervals.count,
            seconds: (low * count) ... (high * count),
            dollars: (low * count * rate / 3600) ... (high * count * rate / 3600)
        )
    }

    static func coldBasis(rates: [Double], requestedCap: Double) -> String {
        let price: String
        if let low = rates.min(), let high = rates.max() {
            let range = low == high ? StudioMoney.perHour(low) : StudioMoney.format(low) + "–" + StudioMoney
                .perHour(high)
            price = "Last available GPU quote " + range + ". Compute checks the price again before rental."
        } else { price = "Compute shows the hourly price before rental." }
        return price + " Requested ceiling " + StudioMoney.format(requestedCap)
            + ". Render duration not measured. Startup and storage are separate."
    }

    var description: String {
        description(for: "this batch", sample: samples == 1 ? "take" : "takes")
    }

    func description(for work: String, sample: String) -> String {
        let time = Int(ceil(seconds.lowerBound / 60)) ... Int(ceil(seconds.upperBound / 60))
        let lower = String(time.lowerBound)
        let minutes = time.lowerBound == time.upperBound ? lower : lower + "–" + String(time.upperBound)
        let low = StudioMoney.format(dollars.lowerBound), high = StudioMoney.format(dollars.upperBound)
        return "About \(minutes) min · \(low == high ? low : low + "–" + high) for \(work), based on "
            + "\(samples) comparable \(sample) on this lease."
    }
}
