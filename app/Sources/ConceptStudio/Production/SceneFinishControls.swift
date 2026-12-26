import PrevisCore
import ShotsMedia
import SwiftUI

struct SceneFinishControls: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit
    let item: SceneCut.Placement
    let placement: SceneEdit.Placement
    let finishes: [TakeRecord]
    let select: (SceneEdit.FinishOverride) -> Void
    @State private var preparing = false
    @State private var confirming = false
    private struct Price {
        let lease: ProductionOperationQuote
        let estimate: ShotRenderEstimate?
        var basis: String {
            lease.description(estimate: estimate)
        }
    }

    @State private var presentedQuote: Price?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker(
                    "Placement override",
                    selection: Binding(get: { placement.finishOverride }, set: { select($0) })
                ) {
                    Text("Scene setting · " + (edit.sceneFinish?.title ?? "No extra finish"))
                        .tag(SceneEdit.FinishOverride.inherit)
                    Text("Use original take").tag(SceneEdit.FinishOverride.source)
                    ForEach(SceneFinish.Settings.allCases, id: \.self) { setting in
                        Text(setting.title).tag(SceneEdit.FinishOverride.operation(setting))
                    }
                }.fixedSize()
                if preparing { ProgressView().controlSize(.small) }
            }
            if let status = item.finishStatus {
                Text(status).font(.callout).accessibilityLabel("Placement finish: " + status)
            }
            if placement.finish(using: edit.sceneFinish) != nil, item.url != nil {
                if let quote = price {
                    Text(quote.basis).font(.caption)
                    Button("Queue placement finish…") {
                        presentedQuote = quote
                        confirming = true
                    }.disabled(preparing)
                } else {
                    ServerlessPostButton(session: session, project: project, sceneID: scene.id, freeze: {
                        try await project.freezeFinish(scene: scene, edit: edit, placementID: item.id)
                    })
                    Button("Open Compute") { session.workspace = .compute }
                }
            }
        }
        .alert("Queue this placement finish?", isPresented: $confirming, presenting: presentedQuote) { quote in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Queue in Compute") { submit(quote) }
        } message: { quote in
            Text("\(item.name) · frames \(item.inFrame)–\(item.outFrameExclusive - 1). \(quote.basis)")
        }
    }

    private var price: Price? {
        guard let lease = ProductionOperationQuote(rental: session.compute.rental),
              let settings = placement.finish(using: edit.sceneFinish),
              let size = item.originalSize else { return nil }
        let estimate = SceneFinish.estimate(
            attempts: finishes,
            quote: lease,
            settings: settings,
            sourceSize: size,
            frames: item.outFrameExclusive - item.inFrame
        )
        return Price(lease: lease, estimate: estimate)
    }

    private func submit(_ quote: Price) {
        guard !preparing else { return }
        preparing = true
        Task {
            defer { preparing = false }
            do {
                var take = try await project.freezeFinish(scene: scene, edit: edit, placementID: item.id)
                take.cost.quotedJobUSD = quote.estimate?.dollars
                take.cost.quoteBasis = quote.basis
                try await session.queueProductionOperation(take, sceneID: scene.id, in: project, quote: quote.lease)
            } catch {
                session.errorMessage = StudioSession.describe(error)
            }
        }
    }
}
