import PrevisCore
import SwiftUI

struct ShotPlanStrip: View {
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let assets: [ProductionAsset]
    let triggers: [String]
    let edit: () -> Void
    @State private var keys: [Int: CGImage] = [:]

    private var frames: [Int] {
        [0] + shot.guideFrames + [shot.frameCount - 1]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Plan").font(.headline)
                Spacer()
                Button { edit() } label: { Text("Edit on the stage").underline() }
                    .buttonStyle(.plain).font(.subheadline.weight(.semibold))
            }
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 10) {
                    keyStrip
                    prompt.frame(minWidth: 150, idealWidth: 175, maxWidth: .infinity)
                }
                VStack(alignment: .leading, spacing: 8) {
                    ScrollView(.horizontal) { keyStrip }
                    prompt
                }
            }
        }
        .task(id: scene) {
            keys = [:]
            await StoryboardFrames.drawKeys(
                scene, shot: shot, frames: frames, catalog: store.catalog, plateFolder: store.plateFolder
            ) { keys[$0] = $1 }
        }
    }

    private var keyStrip: some View {
        HStack(spacing: 8) {
            ForEach(frames, id: \.self) { frame in
                VStack(alignment: .leading, spacing: 5) {
                    Group {
                        if let key = keys[frame] {
                            Image(decorative: key, scale: 1).resizable().scaledToFill()
                        } else { Image(systemName: "viewfinder") }
                    }
                    .frame(width: 108, height: 62).background(InstantPrint.chip).clipped()
                    let time = Duration.seconds(Double(frame) / Double(FrameGrid.fps))
                    Text("\(keyTitle(frame)) · \(time.formatted(.time(pattern: .minuteSecond)))")
                        .font(.caption).monospacedDigit()
                }
                .foregroundStyle(InstantPrint.ink).padding(5).background(InstantPrint.paper)
                .overlay { Rectangle().strokeBorder(InstantPrint.rule.opacity(0.6)) }
                .help("Frame \(frame)")
            }
        }
    }

    private var prompt: some View {
        Text(markedPrompt)
            .font(.system(size: 13)).lineSpacing(3).lineLimit(5).textSelection(.enabled)
            .help(shot.prompt?.text ?? "").foregroundStyle(InstantPrint.ink)
            .padding(9).frame(maxWidth: .infinity, minHeight: 88, alignment: .topLeading)
            .background(InstantPrint.paper).overlay { Rectangle().strokeBorder(InstantPrint.rule.opacity(0.6)) }
    }

    private var markedPrompt: AttributedString {
        var text = AttributedString(shot.prompt?.text ?? "Write the shot prompt on the stage.")
        for word in Set(assets.map(\.name) + triggers) where !word.isEmpty {
            var start = text.startIndex
            while let range = text[start...].range(of: word) {
                text[range].font = .system(size: 13, weight: .bold)
                if triggers.contains(word) { text[range].backgroundColor = InstantPrint.triggerMark }
                start = range.upperBound
            }
        }
        return text
    }

    private func keyTitle(_ frame: Int) -> String {
        if frame == 0 { return "First key" }
        return frame == shot.frameCount - 1 ? "Last key" : "Guide"
    }
}
