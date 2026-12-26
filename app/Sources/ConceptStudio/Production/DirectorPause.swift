import AVFoundation
import Foundation
import PrevisCore
import ShotsMedia

/// Reveal unused source footage around the cut into the answer. Both sides retain their original mix.
struct DirectorPause {
    static let frames = FrameGrid.fps / 2
    let sceneID: SceneID
    let original: SceneEdit
    let proposed: SceneEdit
    let atFrame: Int
    let changes: [String]
    let preview: SceneCut

    static func prepare(
        project: ProductionProject, scene: PrevisScene, edit: SceneEdit, cut: SceneCut, index: Int
    ) async throws -> Self? {
        guard edit.placements.map(\.placementID) == cut.placements.map(\.id),
              cut.placements.indices.contains(index) else { return nil }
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
            while head < min(frames, answer.inFrame), unused(answer.inFrame - head - 1, for: index) {
                head += 1
            }
        }
        let tail = frames - head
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
        let preview = try await project.resolveCut(scene: scene, edit: updated).withCanvas(cut.size)
        guard preview.duration - cut.duration == TakeReviewTiming.shotTime(frames),
              preview.frameDuration == cut.frameDuration,
              zip(cut.placements, preview.placements).allSatisfy({ $0.url == $1.url && $0.issue == $1.issue }) else {
            return nil
        }
        return Self(
            sceneID: scene.id, original: edit, proposed: updated,
            atFrame: Int(answer.offset.convertScale(Int32(FrameGrid.fps), method: .roundHalfAwayFromZero).value),
            changes: changes, preview: preview
        )
    }

    @MainActor func apply(in project: ProductionProject) throws {
        try project.requireWritableScene(sceneID)
        try project.saveEdit(proposed, replacing: original, for: sceneID)
    }

    @MainActor func undo(in project: ProductionProject) throws {
        try project.requireWritableScene(sceneID)
        try project.saveEdit(original, replacing: proposed, for: sceneID)
    }

    /// Use the same two-reel clock as take comparison and the same compositions as export.
    @MainActor func compare(with before: SceneCut, clock: TakeReviewClock) async throws {
        var pair: [TakeReviewClock.Reel] = []
        for cut in [before, preview] {
            let count = Int(cut.duration.convertScale(Int32(FrameGrid.fps), method: .roundHalfAwayFromZero).value)
            let times = (0 ..< count).map(TakeReviewTiming.shotTime)
            let timeline = VideoTimeline(times: times, end: cut.duration)
            guard let timing = TakeReviewTiming(shotStart: .zero, timeline: timeline) else {
                throw StudioError.message("This edit has no playable frames.")
            }
            let item = try await SceneMovie.playerItem(cut)
            let tracks = try await item.asset.loadTracks(withMediaType: .audio)
            pair.append(.init(id: UUID(), item: item, timing: timing, audioTracks: tracks.count))
        }
        try Task.checkCancellation()
        clock.configure(pair, plannedFrames: 1)
        clock.scrub(to: max(0, atFrame - FrameGrid.fps))
        if let last = pair.last, last.audioTracks > 0 { clock.listen(to: .init(reel: last.id, index: nil)) }
    }
}
