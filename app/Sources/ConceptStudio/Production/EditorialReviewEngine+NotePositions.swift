import Foundation
import PrevisCore
import ShotsMedia

/// Where the loaded cut plays a note that was written against an earlier one. A note's stored frames only
/// change when the director accepts an edit or acknowledges changes made elsewhere; until then the note is
/// still played and labelled where the cut now shows its frames.
extension EditorialReviewEngine {
    /// The note as the loaded cut plays it. A note whose frames the cut no longer plays, or whose take
    /// changed, is returned as stored: `staleness` says why.
    func located(_ note: EditorialReviewNote) -> EditorialReviewNote {
        guard revision != note.baselineRevision, let found = currentSpan(of: note, acknowledging: false) else {
            return note
        }
        return note.playing(found.frames, in: found.placed)
    }

    func locatedNote(_ id: UUID) -> EditorialReviewNote? {
        session.notes.first { $0.id == id }.map(located)
    }

    /// The source frames of its placement that a note is about in the loaded cut. A note on a whole placement
    /// follows the whole placement. A note on a moment keeps that moment: nil when the placement left the cut
    /// or no longer plays any of it, or the take changed. Acknowledging keeps the part of a moment that
    /// survived a trim.
    func currentSpan(
        of note: EditorialReviewNote, acknowledging: Bool
    ) -> (frames: Range<Int>, placed: SceneCut.Placement)? {
        guard let placementID = note.placementID,
              let saved = edit.placements.first(where: { $0.placementID == placementID }),
              let placed = cut.placements.first(where: { $0.id == placementID }) else { return nil }
        let whole = placed.inFrame ..< placed.outFrameExclusive
        let before = session.baseline.placements.first { $0.placementID == placementID }
        guard let span = note.sourceRange, before?.sourceRange != span else { return (whole, placed) }

        if let expected = note.expectedTakeID, expected != edit.chosenTakeByShot[saved.shotID] {
            // Another take's frames are other pictures. Acknowledging puts the note on the whole placement.
            return acknowledging ? (whole, placed) : nil
        }
        let kept = span.clamped(to: whole)
        if kept == span { return (span, placed) }
        return acknowledging && !kept.isEmpty ? (kept, placed) : nil
    }

    /// The readout for `frame` of what the player holds: the cut's 24 fps timecode, or an alternate take's
    /// frames counted on that take's own clock.
    func timecode(ofFrame frame: Int) -> String {
        guard let media = activeTakeMedia, let first = media.presentationTimes.first else {
            return EditorialReviewRevision.timecode(frame: frame)
        }
        return EditorialReviewRevision.timecode(
            frame: frame, startingAt: media.presentationTimes.map { $0 - first }, endingAt: media.durationSeconds
        )
    }
}

extension EditorialReviewNote {
    /// This note on `span` of the source frames `placed` plays. A sound audition cued on the timeline moves
    /// with it.
    func playing(_ span: Range<Int>, in placed: SceneCut.Placement) -> Self {
        let timeline = EditorialReviewEngine.timelineFrames(showing: span, in: placed)
        var note = self
        note.sourceStartFrame = span.lowerBound
        note.sourceEndFrameExclusive = span.upperBound
        note.timelineStartFrame = timeline.lowerBound
        note.timelineEndFrameExclusive = timeline.upperBound
        note.alternatives = alternatives.map { $0.slid(byTimelineFrames: timeline.lowerBound - timelineStartFrame) }
        return note
    }
}
