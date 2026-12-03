import AVKit
import ImageIO
import SwiftUI

struct H3CockpitLivePreview: View {
    let feed: H3CockpitLiveFeed
    @State private var player: AVPlayer?

    var body: some View {
        Group {
            if let video = feed.previewVideo {
                VideoPlayer(player: player)
                    .task(id: video) {
                        player?.pause()
                        let next = AVPlayer(url: video)
                        next.isMuted = true
                        player = next
                        next.play()
                    }
                    .onDisappear { player?.pause(); player = nil }
            } else if let animation = feed.previewAnimation {
                AnimatedCockpitPreview(animation: animation)
            } else if let preview = feed.preview {
                Image(nsImage: preview).resizable().scaledToFit()
            }
        }
        .accessibilityLabel("Live Cockpit preview")
    }
}

private struct AnimatedCockpitPreview: NSViewRepresentable {
    let animation: H3CockpitLiveFeed.Animation

    final class Coordinator {
        var animationID: UUID?
    }

    func makeCoordinator() -> Coordinator {
        Coordinator()
    }

    func makeNSView(context _: Context) -> NSImageView {
        let view = NSImageView()
        view.imageScaling = .scaleProportionallyUpOrDown
        return view
    }

    func updateNSView(_ view: NSImageView, context: Context) {
        let coordinator = context.coordinator
        let id = animation.id
        guard coordinator.animationID != id else { return }
        coordinator.animationID = id
        let options = [kCGImageAnimationLoopCount: 1] as CFDictionary
        CGAnimateImageDataWithBlock(animation.data as CFData, options) { [weak view, weak coordinator] _, frame, stop in
            if let view, coordinator?.animationID == id {
                view.image = NSImage(cgImage: frame, size: .zero)
            } else {
                stop.pointee = true
            }
        }
    }

    static func dismantleNSView(_ nsView: NSImageView, coordinator: Coordinator) {
        coordinator.animationID = nil
        nsView.image = nil
    }
}
