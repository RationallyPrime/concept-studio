import PrevisCore
import SwiftUI

struct ShotPlanStrip: View {
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let edit: () -> Void
    @State private var keys: [Int: CGImage] = [:]

    private var frames: [Int] {
        [0] + shot.guideFrames + [shot.frameCount - 1]
    }

    var body: some View {
        PrintPanel(padding: 12) {
            VStack(alignment: .leading, spacing: 9) {
                HStack {
                    Text("Plan").font(.headline)
                    Spacer()
                    Button("Edit on the stage", systemImage: "slider.horizontal.3", action: edit)
                }
                ScrollView(.horizontal) {
                    HStack(alignment: .top, spacing: 8) {
                        ForEach(frames, id: \.self) { frame in
                            VStack(alignment: .leading, spacing: 4) {
                                Group {
                                    if let key = keys[frame] {
                                        Image(decorative: key, scale: 1).resizable().scaledToFit()
                                    } else { Image(systemName: "viewfinder") }
                                }
                                .frame(width: 96, height: 60).background(InstantPrint.chip)
                                Text(keyTitle(frame)).font(.caption.bold())
                                Text("Frame \(frame)").font(.caption).monospacedDigit()
                            }
                        }
                    }
                }
                Text("\(shot.duration, specifier: "%.2f") s from first to last key · \(shot.frameCount) frames")
                    .font(.caption).monospacedDigit()
                Text(shot.prompt?.text ?? "Write the shot prompt on the stage.")
                    .font(.callout).lineLimit(4).textSelection(.enabled).help(shot.prompt?.text ?? "")
            }.foregroundStyle(InstantPrint.ink)
        }
        .task(id: scene) {
            keys = [:]
            await StoryboardFrames.drawKeys(
                scene,
                shot: shot,
                frames: frames,
                catalog: store.catalog,
                plateFolder: store.plateFolder
            ) { keys[$0] = $1 }
        }
    }

    private func keyTitle(_ frame: Int) -> String {
        if frame == 0 { return "First key" }
        return frame == shot.frameCount - 1 ? "Last key" : "Guide"
    }
}
