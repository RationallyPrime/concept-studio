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
    @State private var cleanTake: UUID?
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
        .disabled(readOnly || media == nil)
        VStack(alignment: .leading, spacing: 5) {
            Text("Smooth motion").font(.callout.weight(.semibold))
            Picker("Smooth motion", selection: $interpolate) {
                Text("\(FrameGrid.fps) fps").tag(false)
                Text("\(SceneFinish.Settings.interpolate.outputRate) fps").tag(true)
            }
            .modifier(FinishPickerStyle())
        }
        .disabled(readOnly || media == nil)

        if !readOnly, let take, take.completedMovie != nil, take.outputs.contains(where: { $0.role == .latent }) {
            if take.hasSpeedAdapter {
                Toggle("Refine without the speed adapter", isOn: Binding(
                    get: { cleanTake == take.id }, set: { cleanTake = $0 ? take.id : nil }
                ))
                .disabled(pending)
            }
            ServerlessPostButton(session: session, project: project, sceneID: sceneID, freeze: {
                try project.freezeRefinement(
                    sceneID: sceneID, shotID: take.shotID, takeID: take.id, withoutSpeed: cleanTake == take.id
                )
            }, title: "Review H3 latent refinement…")
                .disabled(pending)
        }
        if !readOnly, session.advancedUser, let take, take.isPromotableLTXDraft {
            Button("Pixel 2×…") { enlarging = true }
                .help("Experimental. Review the size, model files and price before anything renders.")
                .sheet(isPresented: $enlarging) {
                    LTXPixelSheet(session: session, project: project, sceneID: sceneID, draft: take)
                }
        }
        if !readOnly, let take, media != nil, upscale || interpolate {
            ServerlessPostButton(session: session, project: project, sceneID: sceneID, freeze: {
                let passes = try await project.freezeTakeFinishes(
                    sceneID: sceneID, shotID: take.shotID, takeID: take.id, upscale: upscale,
                    interpolate: interpolate && !upscale
                )
                guard let first = passes.first else { throw StudioError.message("Choose a finishing pass.") }
                return first
            }, title: "Review finishing…", smoothAfterUpscale: upscale && interpolate)
                .disabled(pending)
        }
        if pending {
            Text("Finishing in Compute").font(.caption).foregroundStyle(.secondary)
        } else if attempts.last?.execution.state == .failed {
            Text("Finishing failed").font(.caption).foregroundStyle(InstantPrint.attentionText)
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
