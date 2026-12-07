import AVKit
import ShotsMedia
import SwiftUI

struct SceneCutViewer: View {
    let cut: SceneCut?
    let player: AVPlayer
    @State private var time: CMTime = .zero
    @State private var observer: Any?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack {
                Color.black
                VideoPlayer(player: player)
                if let item = current, let issue = item.issue {
                    VStack(spacing: 5) {
                        Label("Storyboard", systemImage: "rectangle.dashed").font(.caption)
                        Text(item.name).font(.headline)
                        Text(issue).font(.caption).multilineTextAlignment(.center).lineLimit(3)
                    }
                    .padding(8).allowsHitTesting(false)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 214)
            HStack {
                if let item = current {
                    Text(item.name).lineLimit(1)
                } else {
                    Text(cut == nil ? "Loading scene…" : "Scene viewer")
                }
                Spacer()
                if let cut {
                    Text("\(clock(time)) / \(clock(cut.duration))")
                        .font(.caption.monospacedDigit()).foregroundStyle(InstantPrint.frameMuted)
                }
            }.font(.callout.weight(.semibold))
        }
        .onAppear {
            observer = player.addPeriodicTimeObserver(
                forInterval: cut?.frameDuration ?? CMTime(value: 1, timescale: 24), queue: .main
            ) { instant in
                MainActor.assumeIsolated { time = instant }
            }
        }
        .onDisappear {
            if let observer { player.removeTimeObserver(observer) }
            observer = nil
        }
    }

    private var current: SceneCut.Placement? {
        guard let cut else { return nil }
        return cut.placements.first { time >= $0.offset && time < $0.offset + $0.duration } ??
            (time == cut.duration ? cut.placements.last : nil)
    }

    private func clock(_ value: CMTime) -> String {
        guard value.isNumeric else { return "0:00.00" }
        let ticks = Int(max(0, value.seconds * 100).rounded(.down))
        return String(format: "%d:%02d.%02d", ticks / 6000, ticks / 100 % 60, ticks % 100)
    }
}
