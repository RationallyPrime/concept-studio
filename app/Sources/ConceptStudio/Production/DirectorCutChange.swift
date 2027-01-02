import AVFoundation
import Foundation
import PrevisCore
import ShotsMedia

/// A change to the cut that a note asked for. It uses what is already filmed, so it costs nothing. Both cuts can be
/// played before it is saved, and it can be undone.
struct DirectorCutChange {
    enum Kind: Hashable {
        case pause
        /// The first and last source frame to play.
        case trim(ClosedRange<Int>)
        case crop(SceneCrop)
    }

    /// An edit worked out but not checked.
    struct Draft {
        let edit: SceneEdit
        let changes: [String]
        /// The cuts part where the shorter placement ends, and not where it starts.
        var startsAlike = false
    }

    let kind: Kind
    let sceneID: SceneID
    let original: SceneEdit
    let proposed: SceneEdit
    /// The cut frame where the difference starts.
    let atFrame: Int
    let changes: [String]
    let before: SceneCut
    let preview: SceneCut

    /// Nil when this cut can't have the change.
    static func prepare(
        _ kind: Kind, for placementID: UUID, in project: ProductionProject, scene: PrevisScene,
        edit: SceneEdit, cut: SceneCut
    ) async throws -> Self? {
        guard edit.placements.map(\.placementID) == cut.placements.map(\.id),
              let index = edit.placements.firstIndex(where: { $0.placementID == placementID }) else { return nil }
        let item = cut.placements[index]
        let draft = switch kind {
        case .pause: try pause(before: index, in: project, scene: scene, edit: edit, cut: cut)
        case let .trim(frames): try trim(item, to: frames, in: edit)
        case let .crop(crop): Self.crop(item, to: crop, at: index, in: edit)
        }
        guard let draft, draft.edit != edit else { return nil }
        let preview = try await project.resolveCut(scene: scene, edit: draft.edit).withCanvas(cut.size)
        // A finish made for the old trim no longer applies, so the picture would change too.
        guard preview.frameDuration == cut.frameDuration,
              zip(cut.placements, preview.placements).allSatisfy({ $0.url == $1.url && $0.issue == $1.issue }),
              kind != .pause || preview.duration - cut.duration == TakeReviewTiming.shotTime(pauseFrames) else {
            return nil
        }
        // Measured in the cut, because a take can have a frame rate of its own.
        let alike = draft.startsAlike ? min(frame(item.duration), frame(preview.placements[index].duration)) : 0
        return Self(
            kind: kind, sceneID: scene.id, original: edit, proposed: draft.edit,
            atFrame: frame(item.offset) + alike, changes: draft.changes, before: cut, preview: preview
        )
    }

    private static func trim(
        _ item: SceneCut.Placement, to frames: ClosedRange<Int>, in edit: SceneEdit
    ) throws -> Draft? {
        guard frames.lowerBound >= 0, frames.upperBound < item.frameCount else { return nil }
        var updated = edit
        try updated.trim(item.id, first: frames.lowerBound, last: frames.upperBound, frameCount: item.frameCount)
        let plays = item.inFrame ..< item.outFrameExclusive
        return Draft(edit: updated, changes: [
            "\(item.name) · play frames \(frames.lowerBound)–\(frames.upperBound) "
                + "instead of \(plays.lowerBound)–\(plays.upperBound - 1)",
        ], startsAlike: frames.lowerBound == plays.lowerBound)
    }

    private static func crop(
        _ item: SceneCut.Placement, to crop: SceneCrop, at index: Int, in edit: SceneEdit
    ) -> Draft? {
        guard item.url != nil, crop.isValid, !crop.isIdentity else { return nil }
        var updated = edit
        updated.placements[index].crop = crop
        return Draft(edit: updated, changes: ["\(item.name) · \(crop.summary)"])
    }

    private static func frame(_ time: CMTime) -> Int {
        Int(time.convertScale(Int32(FrameGrid.fps), method: .roundHalfAwayFromZero).value)
    }

    @MainActor func apply(in project: ProductionProject) throws {
        try project.requireWritableScene(sceneID)
        try project.saveEdit(proposed, replacing: original, for: sceneID, as: kind.stepName)
    }

    @MainActor func undo(in project: ProductionProject) throws {
        try project.takeBack(proposed, to: original, for: sceneID, as: kind.undoName)
    }

    /// Use the same two-reel clock as take comparison and the same compositions as export.
    @MainActor func compare(on clock: TakeReviewClock) async throws {
        var pair: [TakeReviewClock.Reel] = []
        for cut in [before, preview] {
            let times = (0 ..< Self.frame(cut.duration)).map(TakeReviewTiming.shotTime)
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
        clock.scrub(to: start)
        if let last = pair.last, last.audioTracks > 0 { clock.listen(to: .init(reel: last.id, index: nil)) }
    }

    /// A second before the difference.
    var start: Int {
        max(0, atFrame - FrameGrid.fps)
    }
}

private extension DirectorCutChange.Kind {
    /// What Undo calls it.
    var stepName: String {
        switch self {
        case .pause: "Add pause"
        case .trim: "Trim from note"
        case .crop: "Crop from note"
        }
    }

    /// When something else was changed since, going back is a step of its own.
    var undoName: String {
        switch self {
        case .pause: "Remove pause"
        case .trim: "Put trim back"
        case .crop: "Put framing back"
        }
    }
}
