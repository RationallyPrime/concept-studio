import AVKit
import ShotsMedia
import SwiftUI

extension SceneCut {
    /// The placement on screen. The end of the scene still shows the last one.
    func placement(at time: CMTime) -> Placement? {
        placements.first { time >= $0.offset && time < $0.offset + $0.duration } ??
            (time == duration ? placements.last : nil)
    }
}

struct SceneCutViewer: View {
    let cut: SceneCut?
    let player: AVPlayer
    let takeNumbers: [UUID: Int]
    var boards: [UUID: SceneBoard] = [:]
    var playback: SceneBoardPlayback?
    /// What is playing, for labels.
    var noun = "scene"
    @Binding var time: CMTime
    @Binding var playing: Bool
    @State private var observer: Any?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 0) {
                ZStack {
                    Color.black
                    VideoPlayer(player: player)
                    if let item = current, let issue = item.issue {
                        if let board = boards[item.id] {
                            Color.black
                            let moving = playback?.shown.flatMap { $0.frame.placement == item.id ? $0.image : nil }
                            Image(decorative: moving ?? board.image, scale: 1).resizable().scaledToFit()
                                .pictureMark(board.file)
                            Label("Storyboard · " + issue, systemImage: "rectangle.dashed")
                                .font(.caption).lineLimit(2).padding(.horizontal, 8).padding(.vertical, 5)
                                .background(.black.opacity(0.65), in: RoundedRectangle(cornerRadius: 5))
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                                .padding(8)
                        } else {
                            VStack(spacing: 5) {
                                Label("Storyboard", systemImage: "rectangle.dashed").font(.caption)
                                Text(item.name).font(.headline)
                                Text(issue).font(.caption).lineLimit(3)
                            }.multilineTextAlignment(.center).padding(8)
                        }
                    }
                }
                .frame(maxWidth: .infinity).aspectRatio(2.1, contentMode: .fit)
                Text(caption).font(.callout.weight(.medium)).foregroundStyle(InstantPrint.ink)
                    .lineLimit(1).padding(.vertical, 7)
            }
            .padding([.top, .horizontal], 6).background(InstantPrint.paper)
            HStack(spacing: 10) {
                Button { togglePlayback() } label: {
                    Image(systemName: playing ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 28))
                }.buttonStyle(.plain).accessibilityLabel((playing ? "Pause " : "Play ") + noun)
                    .keyboardShortcut(.space, modifiers: [])
                Text(clock(time)).bold()
                Text("of " + clock(cut?.duration ?? .zero)).foregroundStyle(InstantPrint.frameMuted)
                Slider(
                    value: Binding(get: { time.isNumeric ? time.seconds : 0 }, set: { seek($0) }),
                    in: 0 ... max(cut?.duration.seconds ?? 0, 0.01)
                )
                .accessibilityLabel(noun.capitalized + " playhead")
                ViewThatFits {
                    Text("space plays · J K L shuttle")
                    Text("J K L shuttle")
                }.font(.caption).foregroundStyle(InstantPrint.frameMuted)
            }
            .font(.callout.monospacedDigit()).disabled(player.currentItem == nil)
        }
        .focusable().focused($focused)
        .onKeyPress(characters: CharacterSet(charactersIn: "jkl")) { key in
            guard key.modifiers.isEmpty, player.currentItem != nil else { return .ignored }
            switch key.characters {
            case "j": shuttle(backwards: true)
            case "k": player.pause()
            case "l": shuttle(backwards: false)
            default: return .ignored
            }
            return .handled
        }
        .onAppear {
            focused = true
            observer = player.addPeriodicTimeObserver(
                forInterval: CMTime(value: 1, timescale: 24), queue: .main
            ) { instant in
                MainActor.assumeIsolated {
                    time = instant
                    playing = player.rate != 0
                }
            }
        }
        .onReceive(player.publisher(for: \.rate)) { playing = $0 != 0 }
        .onDisappear {
            if let observer { player.removeTimeObserver(observer) }
            observer = nil
        }
    }

    private var current: SceneCut.Placement? {
        cut?.placement(at: time)
    }

    private var caption: String {
        guard let cut, let item = current, let index = cut.placements.firstIndex(where: { $0.id == item.id })
        else { return cut == nil ? "Loading \(noun)…" : noun.capitalized + " viewer" }
        let take = takeNumbers[item.id].map { " · take \($0)" } ?? ""
        return "\(index + 1) · \(item.name)\(take) · " + Self.timestamp(item.duration)
    }

    static func timestamp(_ value: CMTime) -> String {
        let seconds = value.isNumeric ? Int(max(0, value.seconds)) : 0
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private func clock(_ time: CMTime) -> String {
        let fps = Int32((1 / (cut?.frameDuration.seconds ?? 1 / 24)).rounded())
        guard time.isNumeric, fps > 0 else { return "0:00.00" }
        let frames = max(0, time.convertScale(fps, method: .roundTowardZero).value)
        let seconds = frames / Int64(fps)
        return String(format: "%lld:%02lld.%02lld", seconds / 60, seconds % 60, frames % Int64(fps))
    }

    private func seek(_ seconds: Double) {
        player.seek(
            to: CMTime(seconds: seconds, preferredTimescale: 60000),
            toleranceBefore: .zero,
            toleranceAfter: .zero
        )
    }

    private func togglePlayback() {
        guard !playing else { player.pause(); return }
        if let cut, time >= cut.duration { seek(0) }
        player.play()
    }

    private func shuttle(backwards: Bool) {
        let magnitude = min(4, max(1, abs(player.rate) * 2))
        if backwards, player.currentItem?.canPlayReverse != true {
            player.pause()
            seek(max(0, time.seconds - (cut?.frameDuration.seconds ?? 1 / 24)))
        } else {
            if !backwards, let cut, time >= cut.duration { seek(0) }
            player.rate = backwards ? -magnitude : magnitude
        }
    }
}

/// Allocate a readable label to every placement. Ticks and the playhead use the same piecewise scale as the prints.
struct SceneTimeRuler: View {
    let cut: SceneCut
    let time: CMTime
    let width: CGFloat

    static func width(of item: SceneCut.Placement, in cut: SceneCut, strip: CGFloat) -> CGFloat {
        let minimum = min(70, strip / CGFloat(cut.placements.count))
        return minimum + (strip - minimum * CGFloat(cut.placements.count)) * item.duration.seconds / cut.duration
            .seconds
    }

    var body: some View {
        let seconds = cut.duration.seconds
        let preferred = seconds / max(1, width / 120)
        let step = [1.0, 2, 5, 10, 15, 30, 60].first { $0 >= preferred } ?? ceil(preferred / 60) * 60
        ZStack(alignment: .bottomLeading) {
            Rectangle().fill(.secondary.opacity(0.3)).frame(height: 1)
            ForEach(Array(stride(from: 0.0, to: max(0, seconds - seconds * 32 / width), by: step)), id: \.self) { sec in
                HStack(spacing: 3) {
                    Rectangle().frame(width: 1, height: 14)
                    Text(SceneCutViewer.timestamp(CMTime(seconds: sec, preferredTimescale: 600)))
                        .font(.caption.monospacedDigit())
                }.foregroundStyle(.secondary).offset(x: x(at: sec))
            }
            Image(systemName: "arrowtriangle.down.fill").font(.caption)
                .foregroundStyle(InstantPrint.developer).offset(x: min(width - 9, max(0, x(at: time.seconds) - 5)))
        }
        .frame(width: width, height: 20)
        .accessibilityHidden(true)
    }

    private func x(at seconds: Double) -> CGFloat {
        var left = CGFloat.zero
        for item in cut.placements {
            let w = Self.width(of: item, in: cut, strip: width)
            if seconds < (item.offset + item.duration).seconds {
                return left + w * max(0, seconds - item.offset.seconds) / item.duration.seconds
            }
            left += w
        }
        return width
    }
}
