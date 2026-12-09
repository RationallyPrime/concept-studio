import PrevisCore
import SwiftUI

struct ShotStagingStep: View {
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    @Binding var plan: ShotPlan
    let advanced: Bool
    let editBlocking: () -> Void
    @State private var selected = Endpoint.first
    @State private var keys: [Int: CGImage] = [:]

    private enum Endpoint: String, CaseIterable {
        case first = "First frame"
        case last = "Last frame"

        var branch: H3CockpitGraph.Branch {
            self == .first ? .startFrame : .endFrame
        }
    }

    private var frames: [Int] {
        [0] + shot.guideFrames + [shot.frameCount - 1]
    }

    private var hasBlocking: Bool {
        if plan.branches.contains(.controlVideo) || !scene.entities.isEmpty || shot.plateID != nil
            || !shot.guideFrames.isEmpty { return true }
        guard let mark = shot.camera.marks.first else { return false }
        let initial = Shot.make(id: shot.id, name: shot.name, takeID: shot.blockingTakeID, cameraMarkID: mark.id)
        return shot.camera != initial.camera
    }

    var body: some View {
        ShotStepColumns {
            ShotColumnHeading(selected.rawValue)
            Picker("Source", selection: enabled(selected.branch)) {
                Text("Blockout").tag(true)
                Text("None").tag(false)
            }
            .pickerStyle(.radioGroup)
        } center: {
            ShotColumnHeading("Staging")
            HStack(alignment: .top, spacing: 10) {
                ForEach(Endpoint.allCases, id: \.self) { endpoint in
                    frameButton(endpoint)
                }
            }
            Text("Blocking").font(.headline)
            if hasBlocking {
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 6) {
                        ForEach(frames, id: \.self) { frame in
                            VStack(alignment: .leading, spacing: 3) {
                                preview(frame: frame, enabled: true)
                                    .frame(width: 80, height: 56)
                                let time = Duration.seconds(Double(frame) / Double(FrameGrid.fps))
                                Text(time.formatted(.time(pattern: .minuteSecond)))
                                    .font(.caption.monospacedDigit())
                            }
                            .accessibilityLabel("Frame \(frame)")
                        }
                    }
                }
            } else {
                Text("No blocking")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84)
                    .overlay { Rectangle().strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4])) }
            }
        } right: {
            ShotColumnHeading("Blocking")
            Toggle("Follow the blocking", isOn: enabled(.controlVideo))
            Button("Open Blockout", action: editBlocking)
            if advanced { ShotAdvancedControls(section: .blocking, plan: $plan) }
        }
        .task(id: scene) {
            keys = [:]
            await StoryboardFrames.drawKeys(
                scene, shot: shot, frames: frames, catalog: store.catalog, plateFolder: store.plateFolder
            ) { keys[$0] = $1 }
        }
    }

    private func enabled(_ branch: H3CockpitGraph.Branch) -> Binding<Bool> {
        Binding(get: { plan.branches.contains(branch) }, set: { enabled in
            if enabled { plan.branches.insert(branch) } else { plan.branches.remove(branch) }
        })
    }

    private func frameButton(_ endpoint: Endpoint) -> some View {
        Button {
            selected = endpoint
        } label: {
            VStack(alignment: .leading, spacing: 5) {
                Text(endpoint.rawValue).font(.subheadline.weight(.semibold))
                preview(
                    frame: endpoint == .first ? 0 : shot.frameCount - 1,
                    enabled: plan.branches.contains(endpoint.branch)
                )
                .aspectRatio(4 / 3, contentMode: .fit)
                .padding(3)
                .overlay {
                    if selected == endpoint { Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2) }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected == endpoint ? .isSelected : [])
    }

    private func preview(frame: Int, enabled: Bool) -> some View {
        Rectangle().fill(.quaternary)
            .overlay {
                if enabled, let key = keys[frame] {
                    Image(decorative: key, scale: 1).resizable().scaledToFit()
                } else {
                    Rectangle().strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4]))
                }
            }
    }
}
