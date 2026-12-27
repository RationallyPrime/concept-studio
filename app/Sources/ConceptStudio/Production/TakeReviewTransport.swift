import PrevisCore
import SwiftUI

/// The one set of playback controls in Take review. Both pictures follow its shot clock.
struct TakeReviewTransport: View {
    let clock: TakeReviewClock
    let cues: [TakeCue]
    let title: (UUID?) -> String
    let comparesRehearsal: Bool
    var sent: TakeRecord?
    var showsReplay = false
    var showsCuesAndMarks = true

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            controls
            if showsCuesAndMarks, let cue, let reach = sent?.reach(of: cue) {
                Text("\(cue.label): \(reach)").font(.caption).foregroundStyle(InstantPrint.frameMuted)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    /// The picked moment as the take in view recorded it. Another take may not have it, or may have drawn it
    /// differently.
    private var cue: TakeCue? {
        guard let picked = clock.cue else { return nil }
        return cues.first { $0 == picked } ?? cues.first { $0.frame == picked.frame && $0.label == picked.label }
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Button { clock.toggle() } label: {
                Image(systemName: clock.playing ? "pause.fill" : "play.fill")
            }.keyboardShortcut(.space, modifiers: []).accessibilityLabel(clock.playing ? "Pause" : "Play takes")
            if showsReplay {
                Button("Replay") { clock.replay() }
                    .controlSize(.small)
                    .help("Replay from the start or the marked in-point")
            }
            Button { clock.step(-1) } label: { Image(systemName: "backward.frame") }
                .keyboardShortcut(.leftArrow, modifiers: []).accessibilityLabel("Previous frame")
            Button { clock.step(1) } label: { Image(systemName: "forward.frame") }
                .keyboardShortcut(.rightArrow, modifiers: []).accessibilityLabel("Next frame")
            Button(clock.halfSpeed ? "Normal" : "½×") { clock.toggleHalfSpeed() }
                .controlSize(.small)
                .help("Toggle half-speed playback")
            Button(clock.looping ? "Loop on" : "Loop") { clock.toggleLooping() }
                .controlSize(.small)
                .help("Loop playback over the marked span or full take")
            Text(Self.timecode(clock.frame)).bold().monospacedDigit()
            let lock = clock.reels.count < 2 ? "shot time" : comparesRehearsal
                ? "take and rehearsal locked to shot time" : "both takes locked to shot time"
            Text("frame \(clock.frame) of \(clock.frameCount) · \(clock.cueOffset ?? lock)")
                .foregroundStyle(InstantPrint.frameMuted).font(.caption)
            Spacer()
            Text("space plays · ← → one frame · I and O mark a span").font(.caption)
                .foregroundStyle(InstantPrint.frameMuted)
            if showsCuesAndMarks {
                Menu("Cues") {
                    ForEach(cues, id: \.self) { cue in
                        Button("\(Self.timecode(cue.frame))  \(cue.label)") { clock.check(cue) }
                    }
                    if clock.cue != nil {
                        Divider()
                        Button("Stop counting from this cue") { clock.check(nil) }
                    }
                }.fixedSize().controlSize(.small).disabled(cues.isEmpty && clock.cue == nil)
                    .help("Go to a moment marked in Blockout and count frames from it")
                Menu("Marks") {
                    Button("Mark in") { clock.markIn(at: clock.frame) }.keyboardShortcut("i", modifiers: [])
                    Button("Mark out") { clock.markOut(at: clock.frame) }.keyboardShortcut("o", modifiers: [])
                }.fixedSize().controlSize(.small)
            }
            Picker("Listen", selection: Binding(get: { clock.audible }, set: { clock.listen(to: $0) })) {
                Text("Mute").tag(nil as TakeReviewClock.AudioTrack?)
                ForEach(clock.reels, id: \.id) { reel in
                    if reel.audioTracks == 0, clock.audible?.reel == reel.id {
                        Text("\(title(reel.id)) · No sound").tag(clock.audible)
                    }
                    ForEach(0 ..< reel.audioTracks, id: \.self) { index in
                        Text(reel.audioTracks > 1 ? "\(title(reel.id)) · track \(index + 1)" : title(reel.id))
                            .tag(Optional(TakeReviewClock.AudioTrack(reel: reel.id, index: index)))
                    }
                }
            }.fixedSize()
        }
    }

    static func timecode(_ frame: Int) -> String {
        let seconds = frame / FrameGrid.fps
        return String(format: "%d:%02d.%02d", seconds / 60, seconds % 60, frame % FrameGrid.fps)
    }
}
