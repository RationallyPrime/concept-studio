import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// Setup's switch for a cheap first look at an LTX shot.
struct LTXDraftSwitch: View {
    let shot: Shot
    @Binding var plan: ShotPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            Toggle("Draft", isOn: Binding(
                get: { plan.ltxDraftOnly == true }, set: { plan.ltxDraftOnly = $0 ? true : nil }
            ))
            .disabled(plan.ltxDraftOnly != true && plan.source(for: .last) != .none)
            Text(note).font(.caption).foregroundStyle(.secondary)
        }
    }

    private var note: String {
        if plan.source(for: .last) != .none { return LTXClip.draftHasNoLast }
        guard plan.ltxDraftOnly == true, let size = try? ShotFrame(shot: shot, plan: plan).resolution() else {
            return "Experimental. Renders once, without the second pass, so you can choose a take before enlarging it."
        }
        return "One pass at \(String(size.width)) × \(String(size.height)). Choose a draft in Takes to enlarge it to "
            + "\(String(size.width * LTXPixelPromotion.scale)) × \(String(size.height * LTXPixelPromotion.scale)). "
            + "Only enlargement needs a render pod."
    }
}

/// Enlarges the chosen draft once, after showing exactly what will be sent and what it costs.
struct LTXPixelSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: SceneID
    let draft: TakeRecord
    var transport: URLSession = .shared
    @Environment(\.dismiss) private var dismiss
    @State private var installed: JSONObject?
    @State private var earlier: [TakeRecord] = []
    @State private var submitting = false
    @State private var failure: String?

    private var missing: [String]? {
        installed.map(LTXPixelUpscale.missing)
    }

    private struct Change {
        let source: ShotCanvas
        let target: ShotCanvas
        let frames: Int
        let sound: Bool
    }

    private var sizes: Change? {
        guard let media = draft.completedMovie?.media else { return nil }
        let source = ShotCanvas(width: media.width, height: media.height)
        guard let target = try? LTXPixelUpscale.validateSourceCanvas(source) else { return nil }
        return Change(source: source, target: target, frames: media.frameCount, sound: media.audioTracks > 0)
    }

    var body: some View {
        let quote = ProductionOperationQuote(rental: session.compute.rental)
        VStack(alignment: .leading, spacing: 14) {
            Text("Pixel 2×").font(.title2.bold())
            if let sizes {
                VStack(alignment: .leading, spacing: 6) {
                    Text(size(sizes.source) + " → " + size(sizes.target)).bold()
                    Text("Renders the chosen draft again at twice the size, guided by its picture. Small details can "
                        + "change. All \(sizes.frames) frames stay in time.")
                    Text(sizes.sound ? "The draft’s own sound is kept." : "The draft has no sound.")
                    Text("The draft stays chosen. The larger version arrives as a new take.")
                }
            }
            Divider()
            LTXPodCheck(
                session: session, quote: quote, work: "Pixel 2×", missing: missing,
                files: [
                    LTXPixelPromotion.adapterFile, LTXPixelUpscale.transformerFile, LTXPixelUpscale.encoderFile,
                ],
                price: price(quote), transport: transport, installed: $installed
            )
            if let failure {
                Text(failure).foregroundStyle(InstantPrint.attentionText).textSelection(.enabled)
            }
            Spacer(minLength: 0)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if let quote {
                    Button(submitting ? "Checking…" : "Enlarge 1 take") { submit(quote) }
                        .buttonStyle(PrintButtonStyle(kind: .primary))
                        .disabled(submitting || missing?.isEmpty != true || sizes == nil)
                } else {
                    Button("Open Compute") { dismiss(); session.workspace = .compute }
                }
            }
        }
        .padding(22).frame(width: 600, height: 480)
        .environment(\.colorScheme, .light)
        .disabled(submitting)
        .interactiveDismissDisabled(submitting)
        .task { earlier = (try? project.takes(sceneID: sceneID, shotID: draft.shotID)) ?? [] }
    }

    private func size(_ canvas: ShotCanvas) -> String {
        String(canvas.width) + " × " + String(canvas.height)
    }

    private func price(_ quote: ProductionOperationQuote?) -> String {
        guard let quote, let sizes else { return "Nothing renders until you review the price here." }
        return quote.description(estimate: LTXPixelPromotion.estimate(
            attempts: earlier, quote: quote, targetSize: sizes.target, frames: sizes.frames
        ), forTakes: true)
    }

    private func submit(_ quote: ProductionOperationQuote) {
        submitting = true
        failure = nil
        Task { @MainActor in
            defer { submitting = false }
            do {
                try project.requireWritableScene(sceneID)
                let take = try await project.freezeLTXPixelPromotion(
                    sceneID: sceneID, shotID: draft.shotID, takeID: draft.id, quote: quote, attempts: earlier
                )
                try await session.queueOperations(
                    [take], sceneID: sceneID, in: project, quote: quote, transport: transport
                ) {
                    try project.requireWritableScene(sceneID)
                    try project.requireChosenTake(draft.id, shotID: draft.shotID, sceneID: sceneID)
                }
                session.message = "Queued 1 Pixel 2× take."
                dismiss()
            } catch { failure = StudioSession.describe(error) }
        }
    }
}
