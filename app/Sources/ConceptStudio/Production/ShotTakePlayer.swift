import AVFoundation
import SwiftUI

struct ShotTakePlayer: View {
    @Environment(\.isEnabled) private var isEnabled
    let movie: URL?
    let media: TakeMedia?
    let live: H3CockpitLiveFeed?
    let requestedSeconds: Double
    @State private var player = AVPlayer()
    @State private var time = CMTime.zero
    @State private var playing = false
    @State private var duration = CMTime.zero
    @State private var observer: Any?

    private var source: URL? {
        movie ?? live?.previewVideo
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Bound the frame by the scroll viewport. Width-dependent player height can make an
            // AppKit vertical scrollbar alternate between appearing and disappearing.
            Color.black.containerRelativeFrame(.vertical) { height, _ in height * 0.6 }
                .overlay {
                    if source != nil {
                        TakeReviewPicture(player: player)
                    } else if let live, live.hasPreview {
                        H3CockpitLivePreview(feed: live).accessibilityLabel("Preview")
                    } else {
                        Image(systemName: "film").font(.largeTitle).foregroundStyle(.white.opacity(0.45))
                            .accessibilityHidden(true)
                    }
                }
                .overlay(alignment: .topLeading) {
                    if movie == nil, live?.hasPreview == true {
                        Text("Preview").font(.caption.weight(.medium)).padding(.horizontal, 7).padding(.vertical, 3)
                            .foregroundStyle(.white).background(
                                .black.opacity(0.72),
                                in: RoundedRectangle(cornerRadius: 4)
                            )
                            .padding(8)
                    }
                }
                .clipShape(RoundedRectangle(cornerRadius: 7))
            HStack(spacing: 8) {
                Button {
                    if playing { player.pause() } else {
                        if time >= duration { seek(0) }
                        player.play()
                    }
                } label: {
                    Image(systemName: playing ? "pause.fill" : "play.fill").frame(width: 16)
                }
                .buttonStyle(.plain)
                .accessibilityLabel(playing ? "Pause" : "Play")
                Slider(
                    value: Binding(get: { time.isNumeric ? time.seconds : 0 }, set: { seek($0) }),
                    in: 0 ... max(0.01, duration.seconds)
                )
                .accessibilityLabel("Playback position")
                let length = source == nil ? CMTime(seconds: requestedSeconds, preferredTimescale: 600) : duration
                Text(SceneCutViewer.timestamp(time) + " / " + SceneCutViewer.timestamp(length))
                    .font(.caption.monospacedDigit()).fixedSize()
            }
            .foregroundStyle(.secondary)
            .disabled(source == nil || duration <= .zero)
        }
        .task(id: source) {
            player.pause()
            player.replaceCurrentItem(with: nil)
            time = .zero
            duration = .zero
            guard let source else { return }
            let item = AVPlayerItem(url: source)
            player.isMuted = movie == nil
            player.replaceCurrentItem(with: item)
            if let media {
                duration = CMTime(seconds: media.durationSeconds, preferredTimescale: 60000)
            } else if let measured = try? await item.asset.load(.duration), measured.isNumeric,
                      !Task.isCancelled, player.currentItem === item {
                duration = measured
                if isEnabled { player.play() }
            }
        }
        .onChange(of: isEnabled) { _, enabled in
            if !enabled { player.pause() }
        }
        .onAppear {
            let interval = CMTime(value: 1, timescale: 24)
            observer = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { instant in
                MainActor.assumeIsolated { time = instant }
            }
        }
        .onReceive(player.publisher(for: \.rate)) { playing = $0 != 0 }
        .onDisappear {
            player.pause()
            if let observer { player.removeTimeObserver(observer) }
            observer = nil
        }
    }

    private func seek(_ seconds: Double) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 60000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }
}
