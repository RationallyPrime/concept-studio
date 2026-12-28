import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ProductionProject {
    /// Freeze the entire chosen movie independently of any placement or trim in Edit.
    func freezeTakeFinishes(
        sceneID: String, shotID: String, takeID: UUID, upscale: Bool, interpolate: Bool
    ) async throws -> [TakeRecord] {
        guard upscale || interpolate else { return [] }
        try requireChosenTake(takeID, shotID: shotID, sceneID: sceneID)
        let take = try take(sceneID: sceneID, shotID: shotID, id: takeID)
        guard let output = take.completedMovie, let media = output.media,
              let initialTime = media.presentationTimes.first,
              media.matchesClock(count: media.frameCount, fps: FrameGrid.fps, startingAt: initialTime),
              media.width > 0, media.height > 0 else {
            throw StudioError.message("Finishing needs a delivered take at 24 fps.")
        }
        guard !upscale || (media.width.isMultiple(of: 4) && media.height.isMultiple(of: 4)) else {
            throw StudioError.message("Doubling the size needs a frame width and height divisible by four.")
        }
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
        let timeline = try await MediaEditor.videoTimeline(url: movie)
        guard let start = timeline.times.first, timeline.times.count == media.frameCount,
              try RunArtifacts.sha256(of: movie) == output.digest else {
            throw StudioError.message("Restore the delivered movie before finishing this take.")
        }
        let input = try await retainedFinishInput(
            movie, range: CMTimeRange(start: start, end: timeline.end), frames: 0 ..< media.frameCount,
            media: media, owner: take.id, slot: "Whole take"
        )
        guard try RunArtifacts.sha256(of: movie) == output.digest else {
            throw StudioError.message("Restore the delivered movie before finishing this take.")
        }
        let finish = SceneFinish(
            placementID: nil, sourceTakeID: take.id, sourceDigest: output.digest,
            trim: 0 ..< media.frameCount, settings: upscale ? .upscale : .interpolate, media: media
        )
        var first = TakeRecord(
            takeID: UUID(), shotID: shotID, sceneRevision: take.sceneRevision,
            request: finish.request(source: (input.retainedPath as NSString).lastPathComponent), inputs: [input]
        )
        first.origin = finish.settings.rawValue
        first.finish = finish
        return try upscale && interpolate ? [first, interpolation(after: first, sceneID: sceneID)] : [first]
    }

    func interpolation(after first: TakeRecord, sceneID: String) throws -> TakeRecord {
        guard let prior = first.finish, prior.settings == .upscale, prior.placementID == nil,
              let source = try take(sceneID: sceneID, shotID: first.shotID, id: prior.sourceTakeID).completedMovie,
              source.digest == prior.sourceDigest, let media = source.media else {
            throw StudioError.message(SceneFinish.missingUpscale)
        }
        let finish = SceneFinish(
            placementID: nil, sourceTakeID: prior.sourceTakeID, sourceDigest: prior.sourceDigest,
            trim: prior.trim, settings: .interpolate, media: media, after: first
        )
        var second = TakeRecord(
            takeID: UUID(), shotID: first.shotID, sceneRevision: first.sceneRevision,
            request: finish.request(source: ""), inputs: []
        )
        second.origin = finish.settings.rawValue
        second.finish = finish
        return second
    }

    func requireChosenTake(_ takeID: UUID, shotID: String, sceneID: String) throws {
        guard try edit(for: sceneID).chosenTakeByShot[shotID] == takeID.uuidString else {
            throw StudioError.message("Choose the take you want to finish.")
        }
    }

    /// The queued interpolation has a known input job ID, but its output bytes only exist after collection.
    func resolveFinishInput(_ record: inout TakeRecord, sceneID: String) throws {
        guard let finish = record.finish, let upstreamID = finish.upstreamFinishID else { return }
        let upstream = try self.finish(sceneID: sceneID, id: upstreamID)
        guard let prior = upstream.finish, prior.placementID == nil, prior.settings == .upscale,
              prior.sourceTakeID == finish.sourceTakeID, prior.sourceDigest == finish.sourceDigest,
              upstream.shotID == record.shotID, let output = upstream.completedMovie, let media = output.media,
              prior.accepts(media), media.width == finish.targetWidth, media.height == finish.targetHeight,
              let file = ReferenceAssetPaths.confinedURL(relativePath: output.relativePath, in: directory),
              try file.deletingLastPathComponent().standardizedFileURL.path ==
              finishFolder(sceneID: sceneID, id: upstreamID).appendingPathComponent("outputs").standardizedFileURL.path
        else { throw StudioError.message(SceneFinish.missingUpscale) }
        let input = try retainFinishMovie(file, owner: upstreamID, slot: "Whole take")
        guard input.digest == output.digest else {
            throw StudioError.message("Restore the delivered movie before finishing this take.")
        }
        record.inputs = [input]
        record.request = finish.request(source: file.lastPathComponent)
    }
}

extension TakeRecord {
    func finishedMovie(in finishes: [TakeRecord]) -> TakeOutput? {
        finishedRecord(in: finishes)?.completedMovie
    }

    /// The delivered finish of this whole take, or the last of two when smooth motion followed the upscale.
    func finishedRecord(in finishes: [TakeRecord]) -> TakeRecord? {
        guard let source = completedMovie else { return nil }
        let intermediate = Set(finishes.compactMap { record -> UUID? in
            guard let media = record.completedMovie?.media, record.finish?.accepts(media) == true else { return nil }
            return record.finish?.upstreamFinishID
        })
        return finishes.reversed().first { record in
            guard let finish = record.finish, finish.placementID == nil, finish.sourceTakeID == id,
                  finish.sourceDigest == source.digest, !intermediate.contains(record.id),
                  let media = record.completedMovie?.media else { return false }
            return finish.accepts(media)
        }
    }
}
