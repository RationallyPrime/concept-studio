import ConceptCore
import PrevisCore
import SwiftUI

struct TakeFinishControls: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: SceneID
    let take: TakeRecord?
    let finishes: [TakeRecord]
    let readOnly: Bool
    @State private var upscale = false
    @State private var interpolate = false
    @State private var confirming = false
    @State private var cleanTake: UUID?
    @State private var presentedQuote: ProductionOperationQuote?
    @State private var submitting = false
    @State private var enlarging = false

    private var media: TakeMedia? {
        take?.completedMovie?.media
    }

    private var attempts: [TakeRecord] {
        guard let take else { return [] }
        return finishes.filter { $0.finish?.sourceTakeID == take.id }
    }

    private var pending: Bool {
        attempts.contains { ![.failed, .done].contains($0.execution.state) }
    }

    var body: some View {
        ShotColumnHeading("Finishing", help: ShotStepHelp.finishing)
        VStack(alignment: .leading, spacing: 5) {
            Text("Finished size").font(.callout.weight(.semibold))
            Picker("Finished size", selection: $upscale) {
                if let media {
                    Text("\(String(media.width)) × \(String(media.height))").tag(false)
                    let scale = SceneFinish.Settings.upscale.scale
                    Text("\(String(media.width * scale)) × \(String(media.height * scale))").tag(true)
                } else {
                    Text("—").tag(false)
                }
            }
            .modifier(FinishPickerStyle())
        }
        .disabled(readOnly || media == nil || submitting)
        VStack(alignment: .leading, spacing: 5) {
            Text("Smooth motion").font(.callout.weight(.semibold))
            Picker("Smooth motion", selection: $interpolate) {
                Text("\(FrameGrid.fps) fps").tag(false)
                Text("\(SceneFinish.Settings.interpolate.outputRate) fps").tag(true)
            }
            .modifier(FinishPickerStyle())
        }
        .disabled(readOnly || media == nil || submitting)

        if !readOnly, let take, take.completedMovie != nil, take.outputs.contains(where: { $0.role == .latent }) {
            if take.hasSpeedAdapter {
                Toggle("Refine without the speed adapter", isOn: Binding(
                    get: { cleanTake == take.id }, set: { cleanTake = $0 ? take.id : nil }
                ))
                .disabled(TakeRecord.cleanRefinementImage != H3VideoVariant.renderImage || submitting || pending)
                if TakeRecord.cleanRefinementImage != H3VideoVariant.renderImage {
                    Text(TakeRecord.needsCleanWorker).font(.caption).foregroundStyle(.secondary)
                }
            }
            ServerlessPostButton(session: session, project: project, sceneID: sceneID, freeze: {
                try project.freezeRefinement(
                    sceneID: sceneID, shotID: take.shotID, takeID: take.id, withoutSpeed: cleanTake == take.id
                )
            }, title: "Review H3 latent refinement…")
                .disabled(submitting || pending)
        }
        if !readOnly, session.advancedUser, let take, take.isPromotableLTXDraft {
            Button("Pixel 2×…") { enlarging = true }
                .help("Experimental. Review the size, model files and price before anything renders.")
                .sheet(isPresented: $enlarging) {
                    LTXPixelSheet(session: session, project: project, sceneID: sceneID, draft: take)
                }
        }
        let quote = ProductionOperationQuote(rental: session.compute.rental)
        Button {
            presentedQuote = quote
            confirming = true
        } label: {
            Text("Finish chosen take").frame(maxWidth: .infinity)
        }
        .disabled(readOnly || media == nil || !(upscale || interpolate) || submitting || pending || quote == nil)
        .alert("Finish the chosen take?", isPresented: $confirming, presenting: presentedQuote) { quote in
            Button("Cancel", role: .cancel) {}.keyboardShortcut(.defaultAction)
            Button("Queue in Compute") { submit(quote) }
        } message: { quote in
            Text(quote.description)
        }
        if pending {
            Text("Finishing in Compute").font(.caption).foregroundStyle(.secondary)
        } else if attempts.last?.execution.state == .failed {
            Text("Finishing failed").font(.caption).foregroundStyle(InstantPrint.attentionText)
        }
        if !readOnly, media != nil, quote == nil, upscale || interpolate {
            if let take, upscale != interpolate {
                ServerlessPostButton(session: session, project: project, sceneID: sceneID, freeze: {
                    let passes = try await project.freezeTakeFinishes(
                        sceneID: sceneID, shotID: take.shotID, takeID: take.id, upscale: upscale,
                        interpolate: interpolate
                    )
                    guard passes.count == 1, let pass = passes.first else {
                        throw StudioError.message("Select a single finishing pass.")
                    }
                    return pass
                }).disabled(submitting || pending)
            } else if upscale, interpolate {
                Text("Choose one serverless pass at a time or queue both on a pod.").font(.caption)
            }
            Button("Open Compute") { session.workspace = .compute }
        }
    }

    private func submit(_ quote: ProductionOperationQuote) {
        guard !readOnly, !submitting, !pending, let take else { return }
        submitting = true
        Task {
            defer { submitting = false }
            do {
                try await session.queueTakeFinishes(
                    sceneID: sceneID, shotID: take.shotID, takeID: take.id, in: project,
                    upscale: upscale, interpolate: interpolate, quote: quote
                )
            } catch {
                session.errorMessage = StudioSession.describe(error)
            }
        }
    }
}

private struct FinishPickerStyle: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26, *) {
            content.labelsHidden().buttonSizing(.flexible).frame(maxWidth: .infinity)
        } else {
            content.labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
