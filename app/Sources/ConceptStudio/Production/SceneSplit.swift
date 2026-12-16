import AVFoundation
import PrevisCore
import ShotsMedia
import SwiftUI

extension SceneCut {
    /// The part under the playhead and the source frame shown there. Nil on a part's first frame, where there is
    /// nothing to split off, and where no movie is playing.
    func split(at time: CMTime) -> (item: Placement, frame: Int)? {
        guard time.isNumeric,
              let item = placements.first(where: { time >= $0.offset && time < $0.offset + $0.duration }),
              item.url != nil, item.issue == nil else { return nil }
        let count = item.outFrameExclusive - item.inFrame
        // Half a millisecond allows for times rounded by the movie file.
        let into = (time - item.offset).seconds + 0.0005
        let frame = item.inFrame + Int(into * Double(count) / item.range.duration.seconds)
        return frame > item.inFrame && frame < item.outFrameExclusive ? (item, frame) : nil
    }

    /// The part before this one, when the two meet inside the same take.
    func joined(before id: UUID, in edit: SceneEdit) -> Placement? {
        guard let index = placements.firstIndex(where: { $0.id == id }), index > 0,
              edit.placements.map(\.placementID) == placements.map(\.id),
              edit.placements[index - 1].shotID == edit.placements[index].shotID,
              placements[index - 1].url != nil, placements[index].url != nil,
              placements[index - 1].outFrameExclusive == placements[index].inFrame else { return nil }
        return placements[index - 1]
    }
}

extension SceneEdit {
    /// Two parts of the same take, meeting at `frame`. The first keeps its identity and the second follows it.
    mutating func split(_ item: SceneCut.Placement, at frame: Int) throws -> UUID {
        guard frame > item.inFrame, frame < item.outFrameExclusive, let second = repeatPlacement(item.id) else {
            throw StudioError.message("Move the playhead inside a shot to split it.")
        }
        try trim(item.id, first: item.inFrame, last: frame - 1, frameCount: item.frameCount)
        try trim(second, first: frame, last: item.outFrameExclusive - 1, frameCount: item.frameCount)
        return second
    }

    /// Both sides move together, so nothing is repeated, lost or shifted later in the scene.
    mutating func moveCut(between first: SceneCut.Placement, and second: SceneCut.Placement, to frame: Int) throws {
        guard first.outFrameExclusive == second.inFrame, frame > first.inFrame,
              frame < second.outFrameExclusive else {
            throw StudioError.message("Keep at least one frame on each side of the cut.")
        }
        try trim(first.id, first: first.inFrame, last: frame - 1, frameCount: first.frameCount)
        try trim(second.id, first: frame, last: second.outFrameExclusive - 1, frameCount: second.frameCount)
    }
}

struct SceneSplitButton: View {
    let cut: SceneCut?
    let time: CMTime
    let playing: Bool
    let split: (SceneCut.Placement, Int) -> Void

    var body: some View {
        let target = playing ? nil : cut?.split(at: time)
        Button("Split") { if let target { split(target.item, target.frame) } }
            .keyboardShortcut("b", modifiers: .command)
            .disabled(target == nil)
            .help("Split the shot at the playhead. Each part can be trimmed, moved and finished on its own.")
    }
}

/// Move the cut between two parts of one take without changing the length of the scene.
struct SceneJoinControl: View {
    let first: SceneCut.Placement
    let second: SceneCut.Placement
    let move: (Int) -> Void
    @State private var frame: Int

    init(first: SceneCut.Placement, second: SceneCut.Placement, move: @escaping (Int) -> Void) {
        self.first = first
        self.second = second
        self.move = move
        _frame = State(initialValue: second.inFrame)
    }

    var body: some View {
        let limits = first.inFrame + 1 ... second.outFrameExclusive - 1
        HStack {
            Text("Cut from the part before at frame").font(.callout)
            TextField("Cut frame", value: $frame, format: .number.grouping(.never)).labelsHidden()
                .frame(width: 60).monospacedDigit().onSubmit { commit(limits) }
            Stepper("Cut frame", value: $frame, in: limits).labelsHidden()
            Button("Move cut") { commit(limits) }.disabled(!limits.contains(frame) || frame == second.inFrame)
            Spacer()
            Text("The scene stays the same length.").font(.caption).foregroundStyle(.secondary)
        }
    }

    private func commit(_ limits: ClosedRange<Int>) {
        if limits.contains(frame), frame != second.inFrame { move(frame) }
    }
}
