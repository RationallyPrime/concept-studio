import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ProductionProject {
    /// Saves the whole cut, or refuses when it isn't the one this change was made on.
    func saveEdit(
        _ updated: SceneEdit, replacing original: SceneEdit, for sceneID: SceneID, as name: String = "Change cut",
        shot: ShotID? = nil, by author: FilmChange.Author = .person
    ) throws {
        try requireNotBroken(sceneID)
        let place = place(sceneID, shot: shot)
        try history.save(FilmChange(name: name, author: author, place: place)) { film in
            guard let current = try film.read(SceneEdit.self, from: .cut(sceneID)) else {
                throw StudioError.message("The scene edit could not be read.")
            }
            guard current == original else {
                throw try FilmConflict(FilmPart.cut(sceneID), now: FilmPart.text(of: current), at: place)
            }
            try film.write(FilmFile.json(updated), to: .cut(sceneID))
        }
    }

    /// Puts back the cut a sheet's own button replaced. That is Undo when nothing has happened since, and a new step
    /// when something has.
    func takeBack(_ updated: SceneEdit, to original: SceneEdit, for sceneID: SceneID, as name: String) throws {
        try requireWritableScene(sceneID)
        if try edit(for: sceneID) == updated,
           try history.undo(putting: FilmFile.json(original), backIn: .cut(sceneID)) { return }
        try saveEdit(original, replacing: updated, for: sceneID, as: name)
    }

    /// A placement plays its own finish, else the finished version of its take, else the take. `finishRecords` holds
    /// finishes of placements and `takeFinishes` those of whole takes.
    func resolveCut(
        scene: PrevisScene, edit: SceneEdit, finishRecords: [TakeRecord]? = nil, takeFinishes: [TakeRecord]? = nil
    ) async throws -> SceneCut {
        let records = try finishRecords ?? finishes(sceneID: scene.id)
        let wholeTakes = try takeFinishes ?? self.takeFinishes(sceneID: scene.id)
        let byPlacement = Dictionary(grouping: records, by: { $0.finish?.placementID })
        let canvas = edit.placements.first.flatMap { id in scene.shots.first { $0.id == id.shotID }?.canvas }
            ?? scene.shots.first?.canvas ?? .portrait
        var canvasScale = 1.0
        var cadence = TakeReviewTiming.shotTime(1)
        var sources: [ShotID: EditSource] = [:]
        var placements: [SceneCut.Placement] = []
        let shots = Dictionary(scene.shots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for placement in edit.placements {
            try Task.checkCancellation()
            let shot = shots[placement.shotID]
            let source: EditSource
            if let resolved = sources[placement.shotID] {
                source = resolved
            } else {
                source = try await editSource(
                    sceneID: scene.id, shot: shot, chosen: edit.chosenTakeByShot[placement.shotID],
                    takeFinishes: wholeTakes
                )
                sources[placement.shotID] = source
            }
            var item = source.placement(placement, name: shot?.name ?? placement.shotID)
            let settings = placement.finish(using: edit.sceneFinish)
            if let attempts = byPlacement[placement.placementID] {
                var checked = source
                if checked.digest == nil, let file = checked.source?.url {
                    checked.digest = try? RunArtifacts.sha256(of: file)
                    sources[placement.shotID] = checked
                }
                item = resolveFinish(
                    for: item,
                    settings: settings,
                    source: checked,
                    attempts: attempts,
                    sceneID: scene.id
                )
            }
            item = source.finishing(item, asked: settings, usesOriginal: placement.finishOverride == .source)
            if item.url != nil, item.url != source.source?.url, let finished = item.source {
                cadence = min(cadence, finished.frameDuration)
                if let original = item.originalSize, finished.size.width > original.width {
                    canvasScale = max(canvasScale, min(
                        finished.size.width / Double(canvas.width),
                        finished.size.height / Double(canvas.height)
                    ))
                }
            }
            placements.append(item)
        }
        return SceneCut(
            name: scene.name,
            size: CGSize(
                width: (Double(canvas.width) * canvasScale).rounded(),
                height: (Double(canvas.height) * canvasScale).rounded()
            ),
            frameDuration: cadence,
            editFrameDuration: TakeReviewTiming.shotTime(1),
            placements: placements
        )
    }

    private func resolveFinish(
        for original: SceneCut.Placement,
        settings: SceneFinish.Settings?,
        source: EditSource,
        attempts: [TakeRecord],
        sceneID: String
    ) -> SceneCut.Placement {
        var result = original
        result.finishStatus = "Finish out of date"
        guard original.source != nil, let settings, let id = source.takeID,
              let output = source.output, let media = output.media,
              source.digest == output.digest else { return result }
        let expected = SceneFinish(
            placementID: original.id,
            sourceTakeID: id,
            sourceDigest: output.digest,
            trim: original.inFrame ..< original.outFrameExclusive,
            settings: settings,
            media: media
        )
        let matches = attempts.filter { $0.finish == expected }.sorted { $0.execution.queuedAt > $1.execution.queuedAt }
        if let latest = matches.first {
            result
                .finishStatus = "\(settings.title) · \(latest.execution.failure ?? latest.execution.state.label)" +
                finishCost(latest)
        }
        for attempt in matches where attempt.execution.state == .done {
            guard let output = attempt.playableOutput, let media = output.media, expected.accepts(media),
                  let timeline = TakeReviewTiming(media: media)?.timeline, let first = timeline.times.first,
                  let folder = try? finishFolder(sceneID: sceneID, id: attempt.id),
                  let url = ReferenceAssetPaths.confinedURL(relativePath: output.relativePath, in: directory),
                  url.deletingLastPathComponent().standardizedFileURL.path ==
                  folder.appendingPathComponent("outputs").standardizedFileURL.path,
                  (try? RunArtifacts.sha256(of: url)) == output.digest else {
                result.finishStatus = "Restore the collected finish · showing source"
                continue
            }
            let cadence = CMTime(value: 1, timescale: Int32(expected.targetRate))
            let range = CMTimeRange(start: first, end: timeline.end)
            let finished = SceneCut.Source(
                url: url,
                span: range,
                size: CGSize(width: media.width, height: media.height),
                frameDuration: cadence,
                hasAudio: media.audioTracks > 0
            )
            result = SceneCut.Placement(
                id: original.id,
                name: original.name,
                source: finished,
                range: range,
                frameCount: original.frameCount,
                inFrame: original.inFrame,
                outFrameExclusive: original.outFrameExclusive,
                crop: original.crop
            )
            result.originalSize = original.originalSize
            result.frameTimes = original.frameTimes
            result.finishStatus = "\(settings.title) · Collected · \(url.lastPathComponent)" + finishCost(attempt)
            return result
        }
        return result
    }

    private func finishCost(_ attempt: TakeRecord) -> String {
        if let amount = attempt.cost.gpuCost {
            return " · " + StudioMoney.format(amount) + " · " + attempt.cost.basis
        }
        return attempt.cost.quoteBasis.map { " · " + $0 } ?? ""
    }

    private func editSource(
        sceneID: SceneID, shot: Shot?, chosen: String?, takeFinishes: [TakeRecord]
    ) async throws -> EditSource {
        var result = EditSource(plannedFrames: max(1, shot?.frameCount ?? 1), hasChoice: chosen != nil)
        guard let shot else {
            result.issue = "Shot plan missing."
            return result
        }
        guard let chosen else {
            result.issue = "No chosen take."
            return result
        }
        var label = "Take \(chosen)"
        do {
            guard let id = UUID(uuidString: chosen) else { throw StudioError.message("Invalid take ID.") }
            let receipt = try take(sceneID: sceneID, shotID: shot.id, id: id)
            guard let output = receipt.playableOutput, let media = output.media else {
                throw StudioError.message("No delivered playable output.")
            }
            result.takeID = id
            result.output = output
            label += " · " + (output.relativePath as NSString).lastPathComponent
            result.timeline = TakeReviewTiming(media: media)?.timeline
            let url = try reviewMovieURL(output, sceneID: sceneID, shotID: shot.id, takeID: id)
            let timeline = try await MediaEditor.videoTimeline(url: url)
            guard let start = timeline.times.first, let last = timeline.times.last, timeline.end > last,
                  timeline.times.count == media.frameCount else {
                throw StudioError.message("Restore the movie that was delivered for this take.")
            }
            let span = CMTimeRange(start: start, end: timeline.end)
            result.source = SceneCut.Source(
                url: url, span: span, size: CGSize(width: media.width, height: media.height),
                frameDuration: CMTimeMultiplyByRatio(span.duration, multiplier: 1, divisor: Int32(media.frameCount)),
                hasAudio: media.audioTracks > 0
            )
            result.timeline = timeline
            if let record = receipt.finishedRecord(in: takeFinishes) {
                result.digest = try RunArtifacts.sha256(of: url)
                result.finishedTake = try await finishedTake(record, of: result, among: takeFinishes, sceneID: sceneID)
            }
        } catch {
            try Task.checkCancellation()
            result.issue = "\(label) · \(error.localizedDescription)"
        }
        return result
    }

    /// The finished movie of a whole take, checked like the take itself. A trim then plays the same moments of it.
    private func finishedTake(
        _ record: TakeRecord, of source: EditSource, among finishes: [TakeRecord], sceneID: SceneID
    ) async throws -> FinishedTake {
        let upstream = finishes.first { $0.id == record.finish?.upstreamFinishID }
        let settings = [upstream, record].compactMap { $0?.finish?.settings }
        do {
            guard let finish = record.finish, let output = record.completedMovie, let media = output.media,
                  source.digest == source.output?.digest, let original = source.timeline,
                  let url = ReferenceAssetPaths.confinedURL(relativePath: output.relativePath, in: directory),
                  try url.deletingLastPathComponent().standardizedFileURL.path ==
                  finishFolder(sceneID: sceneID, id: record.id).appendingPathComponent("outputs")
                  .standardizedFileURL.path,
                  try RunArtifacts.sha256(of: url) == output.digest else {
                throw StudioError.message("Restore the finished take.")
            }
            let timeline = try await MediaEditor.videoTimeline(url: url)
            let step = finish.targetRate / FrameGrid.fps
            guard let first = timeline.times.first, timeline.times.count == original.times.count * step else {
                throw StudioError.message("Restore the finished take.")
            }
            return FinishedTake(settings: settings, movie: .init(
                source: SceneCut.Source(
                    url: url, span: CMTimeRange(start: first, end: timeline.end),
                    size: CGSize(width: media.width, height: media.height),
                    frameDuration: CMTime(value: 1, timescale: Int32(finish.targetRate)),
                    hasAudio: media.audioTracks > 0
                ),
                times: timeline.times + [timeline.end], step: step
            ))
        } catch {
            try Task.checkCancellation()
            return FinishedTake(settings: settings, movie: nil)
        }
    }
}

private struct FinishedTake {
    struct Movie {
        let source: SceneCut.Source
        /// When each finished frame starts, then when the last one ends.
        let times: [CMTime]
        /// Finished frames for each frame of the take.
        let step: Int
    }

    let settings: [SceneFinish.Settings]
    /// Nil when the delivered file is missing or changed.
    let movie: Movie?
}

private struct EditSource {
    let plannedFrames: Int
    let hasChoice: Bool
    var timeline: VideoTimeline?
    var source: SceneCut.Source?
    var takeID: UUID?
    var output: TakeOutput?
    var digest: String?
    var issue: String?
    var finishedTake: FinishedTake?

    /// Plays the finished take where the placement has no finish of its own, and says what is still missing.
    func finishing(
        _ item: SceneCut.Placement, asked: SceneFinish.Settings?, usesOriginal: Bool
    ) -> SceneCut.Placement {
        // A placement that already plays its own finish differs from the take.
        guard item.url != nil, item.url == source?.url, !usesOriginal else { return item }
        var result = item
        if let finishedTake {
            let titles = finishedTake.settings.map(\.title).joined(separator: ", ")
            if let movie = finishedTake.movie {
                result = SceneCut.Placement(
                    id: item.id, name: item.name, source: movie.source,
                    range: CMTimeRange(
                        start: movie.times[item.inFrame * movie.step],
                        end: movie.times[item.outFrameExclusive * movie.step]
                    ),
                    frameCount: item.frameCount, inFrame: item.inFrame, outFrameExclusive: item.outFrameExclusive,
                    crop: item.crop
                )
                result.originalSize = item.originalSize
                result.frameTimes = item.frameTimes
                result.finishStatus = "Finished take · " + titles
            } else {
                result.finishStatus = "Restore the finished take · showing source"
                result.missingFinish = titles
            }
        }
        if let asked, finishedTake?.movie == nil || finishedTake?.settings.contains(asked) != true {
            result.missingFinish = asked.title
        }
        return result
    }

    func placement(_ placement: SceneEdit.Placement, name: String) -> SceneCut.Placement {
        // A replan can be shorter than a missing take. Its persisted out-point still establishes
        // the edit's end even though the full original frame count is no longer available.
        let count = timeline?.times.count ?? max(plannedFrames, placement.outFrameExclusive ?? 0)
        let lower = placement.inFrame ?? 0
        let upper = placement.outFrameExclusive ?? count
        let valid = lower >= 0 && upper <= count && lower < upper
        let first = valid ? lower : 0
        let end = valid ? upper : count
        func time(_ frame: Int) -> CMTime {
            guard let timeline else { return TakeReviewTiming.shotTime(frame) }
            return frame == count ? timeline.end : timeline.times[frame]
        }
        var problem = issue
        if hasChoice, timeline == nil, placement.outFrameExclusive == nil {
            problem = [problem, "Duration estimated from the shot plan."].compactMap(\.self).joined(separator: " ")
        }
        if !valid {
            problem = [problem, "Trim outside the available \(count) frames."].compactMap(\.self).joined(separator: " ")
        }
        var item = SceneCut.Placement(
            id: placement.placementID,
            name: name,
            source: valid ? source : nil,
            range: CMTimeRange(start: time(first), end: time(end)),
            issue: problem,
            frameCount: count,
            inFrame: first,
            outFrameExclusive: end,
            crop: placement.crop
        )
        if valid, let timeline { item.frameTimes = timeline.times + [timeline.end] }
        return item
    }
}

extension SceneRowSummary {
    /// Choice receipts contain the measured source PTS. Use the editor's trim and cut grid without opening movies.
    static func recordedDuration(_ scene: PrevisScene, edit: SceneEdit, media: [ShotID: TakeMedia]) -> Double? {
        guard !edit.placements.isEmpty else { return nil }
        let timelines = media.compactMapValues { TakeReviewTiming(media: $0)?.timeline }
        let shots = Dictionary(scene.shots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var placements: [SceneCut.Placement] = []
        for placement in edit.placements {
            guard let shot = shots[placement.shotID] else { return nil }
            let chosen = edit.chosenTakeByShot[shot.id] != nil
            let timeline = timelines[shot.id]
            guard !chosen || timeline != nil else { return nil }
            let source = EditSource(plannedFrames: shot.frameCount, hasChoice: chosen, timeline: timeline)
            let item = source.placement(placement, name: shot.name)
            guard item.issue == nil, item.range.duration.isNumeric, item.range.duration > .zero else { return nil }
            placements.append(item)
        }
        return SceneCut(
            name: scene.name,
            size: .zero,
            frameDuration: TakeReviewTiming.shotTime(1),
            placements: placements
        ).duration.seconds
    }
}
