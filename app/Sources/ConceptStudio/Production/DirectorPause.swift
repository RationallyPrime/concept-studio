import Foundation
import PrevisCore
import ShotsMedia

/// Half a second more before the answer, from unused footage around the cut into it. Both sides keep their sound.
extension DirectorCutChange {
    static let pauseFrames = FrameGrid.fps / 2

    /// The edit with the pause, or nil when the trims leave no frames for it.
    static func pause(
        before index: Int, in project: ProductionProject, scene: PrevisScene, edit: SceneEdit, cut: SceneCut
    ) throws -> Draft? {
        let answer = cut.placements[index]
        let preceding = index > 0 ? cut.placements[index - 1] : nil
        // A shot can return after several intervening cuts. Never replay those frames or their dialogue.
        func unused(_ frame: Int, for position: Int) -> Bool {
            !edit.placements.indices.contains { other in
                guard edit.placements[other].shotID == edit.placements[position].shotID else { return false }
                let occupied = cut.placements[other]
                return frame >= occupied.inFrame && frame < occupied.outFrameExclusive
            }
        }
        func available(_ position: Int) throws -> Bool {
            let item = cut.placements[position]
            let placement = edit.placements[position]
            guard item.url != nil, item.issue == nil, placement.finish(using: edit.sceneFinish) == nil,
                  let id = edit.chosenTakeByShot[placement.shotID].flatMap(UUID.init(uuidString:)),
                  let output = try project.take(sceneID: scene.id, shotID: placement.shotID, id: id).completedMovie,
                  let media = output.media, let first = media.presentationTimes.first,
                  media.matchesClock(count: item.frameCount, fps: FrameGrid.fps, startingAt: first),
                  // The cut may play the finished take, which has the same moments.
                  case let url = try project.reviewMovieURL(
                      output, sceneID: scene.id, shotID: placement.shotID, takeID: id
                  ),
                  try RunArtifacts.sha256(of: url) == output.digest else { return false }
            return true
        }

        var updated = edit
        var changes: [String] = []
        var head = 0
        if try answer.inFrame > 0 && available(index) {
            while head < min(pauseFrames, answer.inFrame), unused(answer.inFrame - head - 1, for: index) {
                head += 1
            }
        }
        let tail = pauseFrames - head
        if tail > 0 {
            guard let preceding, preceding.frameCount - preceding.outFrameExclusive >= tail,
                  (try? available(index - 1)) == true else { return nil }
            let start = preceding.outFrameExclusive
            let extra = start ..< (start + tail)
            guard extra.allSatisfy({ unused($0, for: index - 1) }) else { return nil }
            if edit.placements[index - 1].shotID == edit.placements[index].shotID,
               extra.overlaps((answer.inFrame - head) ..< answer.inFrame) { return nil }
            try updated.trim(
                preceding.id, first: preceding.inFrame, last: start + tail - 1, frameCount: preceding.frameCount
            )
            changes.append("\(preceding.name) · restore frames \(start)–\(start + tail - 1) at the end")
        }
        if head > 0 {
            let start = answer.inFrame - head
            try updated.trim(answer.id, first: start, last: answer.outFrameExclusive - 1, frameCount: answer.frameCount)
            changes.append("\(answer.name) · restore frames \(start)–\(answer.inFrame - 1) at the start")
        }
        return Draft(edit: updated, changes: changes, offset: 0)
    }
}
