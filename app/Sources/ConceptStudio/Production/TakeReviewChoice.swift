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

    init(sceneID: SceneID, shotID: ShotID, takeID: UUID, edit: SceneEdit, frameCount: Int, output: URL) {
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
                let start = min(max(0, placement.inFrame ?? 0), frameCount - 1)
                let end = min(max(start + 1, placement.outFrameExclusive ?? frameCount), frameCount)
                if placement.inFrame != nil { replacement.placements[index].inFrame = start }
                if placement.outFrameExclusive != nil { replacement.placements[index].outFrameExclusive = end }
                let oldEnd = placement.outFrameExclusive.map { String($0 - 1) } ?? "end"
                notes
                    .append("Placement \(index + 1): frames \(placement.inFrame ?? 0)–\(oldEnd) → \(start)–\(end - 1).")
            }
        }
        replacement.chosenTakeByShot[shotID] = takeID.uuidString
        proposed = replacement
        affected = notes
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
        return try TakeChoice(
            sceneID: sceneID, shotID: shotID, takeID: takeID, edit: edit(for: sceneID),
            frameCount: timeline.times.count, output: url
        )
    }

    /// Recheck the snapshot after any alert and publish trims and choice in a single write.
    @MainActor func commitChoice(_ choice: TakeChoice) throws {
        let receipt = try take(sceneID: choice.sceneID, shotID: choice.shotID, id: choice.takeID)
        guard let output = receipt.completedMovie,
              try reviewMovieURL(output, sceneID: choice.sceneID, shotID: choice.shotID, takeID: choice.takeID) ==
              choice.output else {
            throw StudioError.message("Restore the original output before choosing this take.")
        }
        guard try edit(for: choice.sceneID) == choice.original else {
            throw StudioError.message("The edit changed. Review its current trims before choosing this take.")
        }
        try AtomicFile.write(JSONEncoder().encode(choice.proposed), to: editURL(for: choice.sceneID))
    }

    @MainActor func addToScene(shotID: ShotID, sceneID: SceneID) throws {
        try requireNotBroken(sceneID)
        let scene = try requireShot(shotID, in: sceneID)
        var edit = try edit(for: sceneID)
        _ = place(shotID, in: scene, edit: &edit)
        try AtomicFile.write(JSONEncoder().encode(edit), to: editURL(for: sceneID))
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
        let planning = try JSONDecoder().decode(ShotsDocument.self, from: Data(contentsOf: shotsURL(for: sceneID)))
        guard let scene = planning.scenes.first(where: { $0.id == sceneID }),
              scene.shots.contains(where: { $0.id == shotID })
        else { throw StudioError.message("Choose a shot in this scene.") }
        return scene
    }
}
