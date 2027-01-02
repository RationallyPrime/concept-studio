import AVFoundation
import ConceptCore
import Foundation
import PrevisCore

/// The exact placements the creator saw before confirming a replacement. Frames in the edit are half-open.
struct TakeChoice {
    let sceneID: SceneID
    let shotID: ShotID
    let takeID: UUID
    let original: SceneEdit
    let proposed: SceneEdit
    let affected: [String]
    let output: URL

    /// `previous` is the take the trims were made on, or nil when they were made on the 24 fps plan.
    init(
        sceneID: SceneID, shotID: ShotID, takeID: UUID, edit: SceneEdit, previous: TakeMedia?,
        timeline: VideoTimeline, output: URL
    ) {
        let frameCount = timeline.times.count
        func moved(_ frame: Int) -> Int {
            Self.frame(at: Self.seconds(atFrame: frame, in: previous), in: timeline)
        }
        self.sceneID = sceneID
        self.shotID = shotID
        self.takeID = takeID
        original = edit
        self.output = output
        var replacement = edit
        var notes: [String] = []
        if edit.chosenTakeByShot[shotID] != takeID.uuidString {
            for index in edit.placements.indices {
                let placement = edit.placements[index]
                guard placement.shotID == shotID, placement.inFrame != nil || placement.outFrameExclusive != nil
                else { continue }
                let start = min(placement.inFrame.map(moved) ?? 0, frameCount - 1)
                let end = max(start + 1, placement.outFrameExclusive.map(moved) ?? frameCount)
                if placement.inFrame != nil { replacement.placements[index].inFrame = start }
                if placement.outFrameExclusive != nil { replacement.placements[index].outFrameExclusive = end }
                let oldEnd = placement.outFrameExclusive.map { String($0 - 1) } ?? "end"
                notes
                    .append("Placement \(index + 1): frames \(placement.inFrame ?? 0)–\(oldEnd) → \(start)–\(end - 1).")
            }
        }
        replacement.chosenTakeByShot[shotID] = takeID.uuidString
        var dates = edit.chosenAtByShot ?? [:]
        dates[shotID] = Date()
        replacement.chosenAtByShot = dates
        proposed = replacement
        affected = notes
    }

    /// The frames of another delivered take that cover the same moments as `frames` of the chosen one: the
    /// trim that choosing `other` would save for a placement trimmed to `frames`.
    static func matching(_ frames: Range<Int>, of chosen: TakeMedia?, in other: TakeMedia) -> Range<Int> {
        guard let timeline = TakeReviewTiming(media: other)?.timeline else {
            let start = max(0, min(frames.lowerBound, other.frameCount - 1))
            return start ..< max(start + 1, min(frames.upperBound, other.frameCount))
        }
        func moved(_ index: Int) -> Int {
            frame(at: seconds(atFrame: index, in: chosen), in: timeline)
        }
        let start = min(moved(frames.lowerBound), timeline.times.count - 1)
        return start ..< max(start + 1, moved(frames.upperBound))
    }

    /// How far into its take a frame starts. The frame after the last one is the take's end.
    private static func seconds(atFrame frame: Int, in media: TakeMedia?) -> Double {
        guard let media, let first = media.presentationTimes.first else {
            return TakeReviewTiming.shotTime(frame).seconds
        }
        guard media.presentationTimes.indices.contains(frame) else { return frame < 0 ? 0 : media.durationSeconds }
        return media.presentationTimes[frame] - first
    }

    /// The frame boundary nearest a moment in the new take. It is never past the end.
    private static func frame(at seconds: Double, in timeline: VideoTimeline) -> Int {
        guard let first = timeline.times.first else { return 0 }
        let starts = (timeline.times + [timeline.end]).map { abs(($0 - first).seconds - seconds) }
        return starts.indices.min { starts[$0] < starts[$1] } ?? 0
    }
}

extension ProductionProject {
    /// Verify membership from the persisted planning and receipt files, and read the movie on disk.
    func prepareChoice(sceneID: SceneID, shotID: ShotID, takeID: UUID) async throws -> TakeChoice {
        try requireShot(shotID, in: sceneID)
        let receipt = try take(sceneID: sceneID, shotID: shotID, id: takeID)
        guard receipt.takeID == takeID, receipt.shotID == shotID,
              let output = receipt.completedMovie, let media = output.media
        else { throw StudioError.message("This take has no delivered movie for this shot.") }
        let url = try reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
        let asset = AVURLAsset(url: url)
        guard try await asset.load(.isPlayable) else { throw StudioError.message("Restore the movie to choose it.") }
        let timeline = try await MediaEditor.videoTimeline(url: url)
        guard timeline.times.count == media.frameCount else {
            throw StudioError.message("The movie length has changed since delivery. Restore the original output.")
        }
        let edit = try edit(for: sceneID)
        let previous = edit.chosenTakeByShot[shotID].flatMap(UUID.init(uuidString:)).flatMap {
            try? take(sceneID: sceneID, shotID: shotID, id: $0)
        }
        return TakeChoice(
            sceneID: sceneID, shotID: shotID, takeID: takeID, edit: edit,
            previous: previous?.playableOutput?.media, timeline: timeline, output: url
        )
    }

    /// Recheck the snapshot after any alert and publish trims and choice in a single write.
    func commitChoice(
        _ choice: TakeChoice, as name: String = "Choose take", by author: FilmChange.Author = .person
    ) throws {
        let receipt = try take(sceneID: choice.sceneID, shotID: choice.shotID, id: choice.takeID)
        guard let output = receipt.completedMovie,
              try reviewMovieURL(output, sceneID: choice.sceneID, shotID: choice.shotID, takeID: choice.takeID) ==
              choice.output else {
            throw StudioError.message("Restore the original output before choosing this take.")
        }
        try saveEdit(
            choice.proposed, replacing: choice.original, for: choice.sceneID, as: name, shot: choice.shotID, by: author
        )
    }

    func addToScene(shotID: ShotID, sceneID: SceneID) throws {
        try requireNotBroken(sceneID)
        let scene = try requireShot(shotID, in: sceneID)
        let original = try edit(for: sceneID)
        var edit = original
        _ = place(shotID, in: scene, edit: &edit)
        try saveEdit(edit, replacing: original, for: sceneID, as: "Add shot to cut", shot: shotID)
    }

    func place(_ shotID: ShotID, in scene: PrevisScene, edit: inout SceneEdit) -> UUID {
        let chosen = edit.chosenTakeByShot[shotID].flatMap(UUID.init(uuidString:))
        let record = chosen.flatMap { try? take(sceneID: scene.id, shotID: shotID, id: $0) }
        return edit.place(shotID, in: scene, media: record?.playableOutput?.media)
    }

    func reviewMovieURL(_ output: TakeOutput, sceneID: SceneID, shotID: ShotID, takeID: UUID) throws -> URL {
        let folder = try takeFolder(sceneID: sceneID, shotID: shotID, id: takeID).appendingPathComponent("outputs")
        let url = directory.appendingPathComponent(output.relativePath).standardizedFileURL.resolvingSymlinksInPath()
        guard url.deletingLastPathComponent().path == folder.standardizedFileURL.resolvingSymlinksInPath().path,
              FileManager.default.isReadableFile(atPath: url.path) else {
            throw StudioError.message("Restore the delivered movie in this take’s outputs folder.")
        }
        return url
    }

    @discardableResult
    private func requireShot(_ shotID: ShotID, in sceneID: SceneID) throws -> PrevisScene {
        let file = try FilmFile.blockout(sceneID).url(in: directory)
        let planning = try JSONDecoder().decode(ShotsDocument.self, from: Data(contentsOf: file))
        guard let scene = planning.scenes.first(where: { $0.id == sceneID }),
              scene.shots.contains(where: { $0.id == shotID })
        else { throw StudioError.message("Choose a shot in this scene.") }
        return scene
    }
}
