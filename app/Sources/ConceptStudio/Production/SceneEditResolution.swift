import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension ProductionProject {
    /// Match Choose's optimistic check. Reordering and trimming can publish only the placements,
    /// and cannot overwrite a choice or placement made since the editor opened.
    @MainActor func updatePlacements(
        for sceneID: SceneID,
        edit original: SceneEdit,
        placements: [SceneEdit.Placement]
    ) throws {
        guard try edit(for: sceneID) == original else {
            throw StudioError.message("The scene changed. Review the current edit and try again.")
        }
        var updated = original
        updated.placements = placements
        try AtomicFile.write(JSONEncoder().encode(updated), to: editURL(for: sceneID))
    }

    func resolveCut(scene: PrevisScene, edit: SceneEdit) async throws -> SceneCut {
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
                    sceneID: scene.id, shot: shot, chosen: edit.chosenTakeByShot[placement.shotID]
                )
                sources[placement.shotID] = source
            }
            placements.append(source.placement(placement, name: shot?.name ?? placement.shotID))
        }
        let canvas = edit.placements.first.flatMap { shots[$0.shotID]?.canvas } ?? scene.shots.first?
            .canvas ?? .portrait
        return SceneCut(
            name: scene.name,
            size: CGSize(width: canvas.width, height: canvas.height),
            frameDuration: TakeReviewTiming.shotTime(1),
            placements: placements
        )
    }

    private func editSource(sceneID: SceneID, shot: Shot?, chosen: String?) async throws -> EditSource {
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
        } catch {
            try Task.checkCancellation()
            result.issue = "\(label) · \(error.localizedDescription)"
        }
        return result
    }
}

private struct EditSource {
    let plannedFrames: Int
    let hasChoice: Bool
    var timeline: VideoTimeline?
    var source: SceneCut.Source?
    var issue: String?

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
        return .init(
            id: placement.placementID,
            name: name,
            source: valid ? source : nil,
            range: CMTimeRange(start: time(first), end: time(end)),
            issue: problem,
            frameCount: count,
            inFrame: first,
            outFrameExclusive: end
        )
    }
}
