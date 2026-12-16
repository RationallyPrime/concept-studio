import PrevisCore
import ShotsMedia
import SwiftUI

struct ShotBlockingStrip: View {
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let guide: BlockingGuide?
    @State private var evaluator: ShotEvaluator?
    @State private var guideError: String?
    @State private var thumbnails: [Int: CGImage] = [:]
    @State private var camera = ShotCameraPreviewSession()
    @State private var showsPreview = false

    private var lastFrame: Int {
        shot.frameCount - 1
    }

    private var samples: [Int] {
        let count = min(6, shot.frameCount)
        return (0 ..< count).map { $0 * lastFrame / max(1, count - 1) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            ShotColumnHeading("Blocking", help: ShotStepHelp.blockingPreview)
            if shot.hasBlocking(in: scene) {
                if let guideError { Text(guideError).foregroundStyle(.secondary) }
                strip
                transport
                if showsPreview { preview }
            } else {
                let well = RoundedRectangle(cornerRadius: 7)
                Text("No blocking")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 84)
                    .background(.quaternary.opacity(0.5), in: well)
                    .overlay { well.strokeBorder(InstantPrint.rule, style: StrokeStyle(dash: [4, 3])) }
            }
        }
        .task(id: scene) {
            store.isPlaying = false
            showsPreview = false
            thumbnails = [:]
            evaluator = nil
            guideError = nil
            guard shot.hasBlocking(in: scene) else { return }
            if let guide {
                do {
                    let source = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: store.catalog)
                    evaluator = source
                    for frame in samples {
                        thumbnails[frame] = try guide.image(source.frame(frame))
                    }
                } catch { guideError = error.localizedDescription }
                return
            }
            await StoryboardFrames.drawKeys(
                scene, shot: shot, frames: samples, catalog: store.catalog, plateFolder: store.plateFolder
            ) { thumbnails[$0] = $1 }
        }
        .task(id: store.playbackTaskID) { await store.playTimeline() }
        .onDisappear {
            store.isPlaying = false
            camera.cancel()
        }
    }

    private var strip: some View {
        HStack(spacing: 2) {
            ForEach(samples, id: \.self) { frame in
                Rectangle().fill(.quaternary).overlay {
                    if let thumbnail = thumbnails[frame] {
                        Image(decorative: thumbnail, scale: 1).resizable().scaledToFill()
                    }
                }.clipped()
            }
        }
        .aspectRatio(8, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 6))
        .accessibilityHidden(true)
    }

    private var transport: some View {
        HStack(spacing: 10) {
            Button {
                showsPreview = true
                store.toggleShotsPlayback()
            } label: {
                Image(systemName: store.isPlaying ? "pause.fill" : "play.fill")
            }
            .buttonStyle(.plain)
            .accessibilityLabel(store.isPlaying ? "Pause blocking" : "Play blocking")
            Slider(value: Binding(get: { Double(store.playhead) }, set: { position in
                store.isPlaying = false
                store.playhead = Int(position.rounded())
                showsPreview = true
            }), in: 0 ... Double(max(1, lastFrame)))
                .accessibilityLabel("Blocking playhead")
            Text("\(clock(store.playhead)) / \(clock(lastFrame))")
                .font(.callout.monospacedDigit()).fixedSize()
        }
        .foregroundStyle(.secondary)
    }

    private var preview: some View {
        Rectangle().fill(InstantPrint.frame)
            .aspectRatio(shot.canvas.aspect, contentMode: .fit)
            .overlay {
                if let guide, let evaluator, let image = try? guide.image(evaluator.frame(store.playhead)) {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else if guide == nil, let image = camera.renderedImage {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                }
            }
            .frame(maxWidth: .infinity, maxHeight: 240)
            .accessibilityLabel("Frame \(store.playhead)")
            .task(id: store.playhead) {
                // A slow render may span several clock ticks. Finish it, then draw the latest playhead.
                guard guide == nil else { return }
                await camera.waitForIdle()
                guard !Task.isCancelled else { return }
                camera.requestRender(for: store)
            }
    }

    private func clock(_ frame: Int) -> String {
        Duration.seconds(frame / FrameGrid.fps).formatted(.time(pattern: .minuteSecond))
    }
}
