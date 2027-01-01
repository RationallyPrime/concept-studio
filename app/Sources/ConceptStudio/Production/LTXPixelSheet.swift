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
        return "One pass at \(String(size.width)) × \(String(size.height)). Select a draft in Takes to enlarge it to "
            + "\(String(size.width * LTXPixelPromotion.scale)) × \(String(size.height * LTXPixelPromotion.scale)). "
            + "Review the separate serverless price before enlarging."
    }
}

/// Enlarges the selected draft once, after showing exactly what will be sent and what it costs.
struct LTXPixelSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: SceneID
    let draft: TakeRecord
    @Environment(\.dismiss) private var dismiss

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
        VStack(alignment: .leading, spacing: 14) {
            Text("Pixel 2×").font(.title2.bold())
            if let sizes {
                VStack(alignment: .leading, spacing: 6) {
                    Text(size(sizes.source) + " → " + size(sizes.target)).bold()
                    Text("Renders this draft again at twice the size, guided by its picture. Small details can "
                        + "change. All \(sizes.frames) frames stay in time.")
                    Text(sizes.sound ? "The draft’s own sound is kept." : "The draft has no sound.")
                    Text("The draft and your cut stay as they are. The larger version arrives as a new take.")
                }
            }
            Divider()
            Link("Review Pixel 2× adapter access", destination: URL(
                string: "https://huggingface.co/" + LTXPixelPromotion.adapterRepo
            )!)
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                ServerlessPostButton(
                    session: session, project: project, sceneID: sceneID, freeze: {
                        try project.requireWritableScene(sceneID)
                        return try await project.freezeLTXPixelPromotion(
                            sceneID: sceneID, shotID: draft.shotID, takeID: draft.id
                        )
                    }, collected: { _ in dismiss() }, title: "Review Pixel 2× on RunPod…"
                )
                .buttonStyle(PrintButtonStyle(kind: .primary))
                .disabled(sizes == nil)
            }
        }
        .padding(22).frame(width: 540)
        .environment(\.colorScheme, .light)
    }

    private func size(_ canvas: ShotCanvas) -> String {
        String(canvas.width) + " × " + String(canvas.height)
    }
}

/// Keep the transfer summary separate from the editable setup and the selected draft.
struct LTXTransferSummary: View {
    let take: TakeRecord
    let keys: LTXKeyReview?

    var body: some View {
        if let sheet = take.ingredients {
            Text("LTX-2.5 · \(sheet.backbone.title) · \(sheet.sheetWidth) × \(sheet.sheetHeight)")
            Text("The worker receives the approved sheet and both parts of the prompt.")
        } else if let pixel = take.pixelPromotion {
            Text("LTX-2.5 · INT8 · \(pixel.targetWidth) × \(pixel.targetHeight) · \(pixel.frameCount) frames")
            Text("The worker receives the complete draft and its prompt. The original and your cut stay as they are.")
        } else {
            if let keys, !keys.images.isEmpty { keys.preview }
            ForEach(take.request.routes.filter { $0.method == .adapter }) { route in
                Text("Use \(route.slug) at \(route.strength.formatted()).")
            }
            Text("The LTX worker receives the shot text and any selected pictures and adapters.")
        }
    }
}
