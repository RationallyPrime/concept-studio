import AVFoundation
import PrevisCore
import ShotsMedia
import SwiftUI

extension SceneCut {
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
    mutating func moveCut(
        between first: SceneCut.Placement, and second: SceneCut.Placement, to frame: Int, in cut: SceneCut
    ) throws {
        guard cut.positions(between: first, and: second).contains(frame) else {
            throw StudioError.message("Choose a frame between the two parts that keeps the scene the same length.")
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
    let current: Int
    let positions: [Int]
    let move: (Int) -> Void
    @State private var frame: Int

    init(cut: SceneCut, first: SceneCut.Placement, second: SceneCut.Placement, move: @escaping (Int) -> Void) {
        current = second.inFrame
        positions = cut.positions(between: first, and: second)
        self.move = move
        _frame = State(initialValue: second.inFrame)
    }

    var body: some View {
        HStack {
            Text("Cut from the part before at frame").font(.callout)
            TextField("Cut frame", value: $frame, format: .number.grouping(.never)).labelsHidden()
                .frame(width: 60).monospacedDigit().onSubmit(commit)
            Stepper("Cut frame") {
                frame = positions.first { $0 > frame } ?? frame
            } onDecrement: {
                frame = positions.last { $0 < frame } ?? frame
            }.labelsHidden()
            Button("Move cut", action: commit).disabled(!positions.contains(frame) || frame == current)
            Spacer()
            Text(note).font(.caption).foregroundStyle(.secondary)
        }.disabled(positions.isEmpty)
    }

    private var note: String {
        if positions.contains(frame) || frame == current { return "The scene stays the same length." }
        let near = [positions.last { $0 < frame }, positions.first { $0 > frame }].compactMap { $0.map(String.init) }
        return near.isEmpty ? "This cut cannot move without changing the scene’s length."
            : "Choose frame " + near.joined(separator: " or ") + " to keep the scene the same length."
    }

    private func commit() {
        if positions.contains(frame), frame != current { move(frame) }
    }
}
