import Foundation
import PrevisCore
import ShotsMedia

/// What is said in the takes a cut plays.
struct SceneSpokenLines: Equatable {
    /// By placement, on the clock of the take it plays.
    var lines: [UUID: [SceneSubtitles.Line]] = [:]
    /// Shots whose take kept no lines of its own, so these are the lines in Blockout now.
    var borrowed: [String] = []
}

extension ProductionProject {
    /// Lines come from the shot as it was when the take was made. Later changes in Blockout are not in the movie.
    func spokenLines(in scene: PrevisScene, edit: SceneEdit) throws -> SceneSpokenLines {
        var spoken = SceneSpokenLines()
        for (shotID, placements) in Dictionary(grouping: edit.placements, by: \.shotID) {
            guard let shot = scene.shots.first(where: { $0.id == shotID }),
                  let chosen = edit.chosenTakeByShot[shotID] else { continue }
            let takes = try readableTakes(sceneID: scene.id, shotID: shotID).takes
            guard let take = takes.first(where: { $0.id.uuidString == chosen }) else { continue }
            let (lines, kept) = Self.spokenLines(of: take, among: takes, shot: shot)
            if !kept, !lines.isEmpty { spoken.borrowed.append(shot.name) }
            for placement in placements {
                spoken.lines[placement.placementID] = lines
            }
        }
        spoken.borrowed.sort()
        return spoken
    }

    /// A repair, refinement or enlargement speaks its parent's lines, except where it replaced one.
    private static func spokenLines(
        of take: TakeRecord, among takes: [TakeRecord], shot: Shot
    ) -> (lines: [SceneSubtitles.Line], kept: Bool) {
        var chain = [take], seen: Set<UUID> = [take.id]
        while let last = chain.last, last.setup == nil,
              let parent = takes.first(where: { $0.id == last.parentTakeID }), seen.insert(parent.id).inserted {
            chain.append(parent)
        }
        let setup = chain.last?.setup
        var lines = (setup?.shot ?? shot).dialogue.map {
            SceneSubtitles.Line($0.text, start: FrameGrid.time(ofFrame: $0.startFrame), spoken: $0.recording?.duration)
        }
        for repair in chain.reversed().compactMap(\.repair) where repair.operation.needsRecording {
            let start = FrameGrid.time(ofFrame: repair.frames.lowerBound)
            let end = FrameGrid.time(ofFrame: repair.frames.upperBound)
            lines.removeAll { line in
                let replaced = min(end, line.start + line.duration) - max(start, line.start)
                return (start ..< end).contains(line.start) || replaced >= line.duration / 2
            }
            lines.append(SceneSubtitles.Line(
                repair.change,
                start: start,
                spoken: repair.recordingDuration ?? (end - start)
            ))
        }
        return (lines, setup != nil)
    }
}
