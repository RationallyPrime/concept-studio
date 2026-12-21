import Foundation
import PrevisCore
import ShotsMedia

extension EditorialReviewEngine {
    func staleness(for note: EditorialReviewNote) -> EditorialNoteStaleness {
        note.staleness(against: edit, cut: cut, baseline: session.baseline)
    }

    func reloadFromDisk() async throws {
        let latestEdit = try project.edit(for: scene.id)
        let latestCut = try await project.resolveCut(scene: scene, edit: latestEdit)
        edit = latestEdit
        cut = latestCut
        revision = try EditorialReviewRevision.digest(of: latestEdit)
        drift = session.baseline.diff(against: latestEdit, cut: latestCut, scene: scene)
        cutLoaded = false
        // The reloaded cut replaces whatever was in the player, so an audition or alternate take cannot stay
        // selected over it: go back to the same note in the cut, or to the full cut.
        let selected: UUID? = switch activeMode {
        case .fullCut: nil
        case let .noteInCut(noteID), let .alternative(noteID, _): noteID
        }
        if let selected, session.notes.contains(where: { $0.id == selected }) {
            await selectNote(selected)
        } else {
            await playFullCut()
        }
    }

    /// Re-anchors the review baseline after the director has inspected what moved in the cut. Each note
    /// stays on what it was about: a whole placement, or the moment inside one.
    func acknowledgeCutChanges() async throws {
        try await reloadFromDisk()
        let baseline = try EditorialReviewBaseline.capture(edit: edit, cut: cut, scene: scene)
        // Notes are found in the new cut against the baseline they were written for, before it is replaced.
        session.notes = session.notes.map { note in
            var note = note
            if note.placementID != nil {
                // A note whose placement left the cut, or stopped playing its moment, has nothing to be
                // anchored to: it stays stale.
                guard let found = currentSpan(of: note, acknowledging: true) else { return note }
                note = note.playing(found.frames, in: found.placed)
                note.expectedTakeID = baseline.placements.first { $0.placementID == found.placed.id }?.takeID
            }
            note.baselineRevision = baseline.revision
            return note
        }
        session.baseline = baseline
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
        drift = session.baseline.diff(against: edit, cut: cut, scene: scene)
        if case let .noteInCut(noteID) = activeMode { await selectNote(noteID) }
    }

    func dismiss(noteID: UUID) throws {
        guard let index = session.notes.firstIndex(where: { $0.id == noteID }) else { return }
        session.notes[index].decision = .dismissed(at: Date())
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
    }

    func revise(noteID: UUID, text: String) throws {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw StudioError.message("Enter the revised direction before saving.")
        }
        guard let index = session.notes.firstIndex(where: { $0.id == noteID }) else { return }
        session.notes[index].body = trimmed
        session.notes[index].decision = .revised(note: trimmed, at: Date())
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
    }

    func reopen(noteID: UUID) throws {
        guard let index = session.notes.firstIndex(where: { $0.id == noteID }) else { return }
        session.notes[index].decision = .pending
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
    }

    func saveSession() throws {
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
    }

    func replaceSession(_ updated: EditorialReviewSession) async throws {
        try project.saveEditorialReview(updated, for: scene.id)
        session = updated
        drift = session.baseline.diff(against: edit, cut: cut, scene: scene)
        await playFullCut()
    }

    /// Accepts one local, reversible editorial alternative into `scene.json` using the app's canonical
    /// edit operations. Refuses stale cuts and refuses to auto-render proposed repairs.
    func accept(
        alternativeID: UUID,
        in noteID: UUID,
        history: SceneEditHistory? = nil
    ) async throws {
        guard let noteIndex = session.notes.firstIndex(where: { $0.id == noteID }) else {
            throw StudioError.message("Select a review note first.")
        }
        let note = session.notes[noteIndex]
        guard let alternative = note.alternatives.first(where: { $0.id == alternativeID }) else {
            throw StudioError.message("Choose an alternative to accept.")
        }
        if case .proposedRepair = alternative {
            throw StudioError.message(
                "A proposed repair needs a separate mask and cost review before rendering. " +
                    "Use Review repair & price instead."
            )
        }

        // A trim or crop edits the placement it names. After a split that can be another part than the one the
        // note now sits on, and applying it there would cut the wrong frames.
        if let target = alternative.placementID, let placed = note.placementID, target != placed {
            throw StudioError.message(
                "This suggestion was written before its placement was split. Ask for a new review of this part."
            )
        }
        let (diskEdit, diskCut) = try await verifyFreshCut(for: note)
        try project.requireWritableScene(scene.id)
        // Changes made elsewhere since review are still waiting to be inspected. Other notes keep being
        // compared against the cut they were written for, so this accept must not move that baseline.
        let changedElsewhere = session.baseline.diff(against: diskEdit, cut: diskCut, scene: scene).isStale
        let detail = try await commitAlternative(alternative, diskEdit: diskEdit, diskCut: diskCut, history: history)
        try await advanceSessionAfterAccept(noteID: noteID, detail: detail, keepingBaseline: changedElsewhere)
    }

    /// Applies a reversible crop to either the whole placement or ONLY the approved sub-span
    /// (by splitting cleanly so surrounding frames stay untouched and total duration & audio match).
    func applyCrop(
        _ audition: EditorialAlternative.CropAudition,
        to sourceEdit: SceneEdit,
        cut: SceneCut
    ) throws -> SceneEdit {
        guard audition.crop.isValid else {
            throw StudioError.message("Choose a valid framing crop inside the picture.")
        }
        guard let resolved = cut.placements.first(where: { $0.id == audition.placementID }),
              let index = sourceEdit.placements.firstIndex(where: { $0.placementID == audition.placementID }) else {
            throw StudioError.message("This placement is no longer in the cut.")
        }
        var updated = sourceEdit
        let targetCrop: SceneCrop? = audition.crop.isIdentity ? nil : audition.crop

        guard let span = audition.sourceRange else {
            updated.placements[index].crop = targetCrop
            return updated
        }
        guard span.lowerBound >= resolved.inFrame, span.upperBound <= resolved.outFrameExclusive, !span.isEmpty else {
            throw StudioError.message(
                "Crop frames \(span.lowerBound)–\(span.upperBound - 1) must stay inside the placement’s trim " +
                    "(\(resolved.inFrame)–\(resolved.outFrameExclusive - 1))."
            )
        }
        if span.lowerBound == resolved.inFrame, span.upperBound == resolved.outFrameExclusive {
            updated.placements[index].crop = targetCrop
            return updated
        }

        // Each part is rounded to the edit's frame grid on its own, as when splitting by hand in Edit.
        guard cut.keepsLength(dividing: resolved, around: span) else {
            throw StudioError.message(
                "Cropping only frames \(span.lowerBound)–\(span.upperBound - 1) would change the scene’s length: " +
                    "this take’s frames do not meet the edit’s frame grid there. " +
                    "Crop the whole placement, or frames that start and end on an edit frame."
            )
        }
        var targetID = audition.placementID
        if span.lowerBound > resolved.inFrame {
            targetID = try updated.split(resolved, at: span.lowerBound)
        }
        if span.upperBound < resolved.outFrameExclusive {
            let middlePlacement = SceneCut.Placement(
                id: targetID,
                name: resolved.name,
                source: resolved.source,
                range: resolved.range,
                frameCount: resolved.frameCount,
                inFrame: span.lowerBound,
                outFrameExclusive: resolved.outFrameExclusive
            )
            _ = try updated.split(middlePlacement, at: span.upperBound)
        }
        guard let croppedIndex = updated.placements.firstIndex(where: { $0.placementID == targetID }) else {
            throw StudioError.message("Could not locate the split segment to crop.")
        }
        updated.placements[croppedIndex].crop = targetCrop
        return updated
    }

    private func verifyFreshCut(for note: EditorialReviewNote) async throws -> (SceneEdit, SceneCut) {
        let diskEdit = try project.edit(for: scene.id)
        let diskCut = try await project.resolveCut(scene: scene, edit: diskEdit)
        let liveDrift = session.baseline.diff(against: diskEdit, cut: diskCut, scene: scene)
        let noteStaleness = note.staleness(against: diskEdit, cut: diskCut, baseline: session.baseline)
        if noteStaleness.isStale {
            edit = diskEdit
            cut = diskCut
            revision = try EditorialReviewRevision.digest(of: diskEdit)
            drift = liveDrift
            let summary = noteStaleness.reasons.joined(separator: " ")
            throw StudioError.message("The cut changed since review. \(summary) Inspect the changes before applying.")
        }
        return (diskEdit, diskCut)
    }

    private func commitAlternative(
        _ alternative: EditorialAlternative,
        diskEdit: SceneEdit,
        diskCut: SceneCut,
        history: SceneEditHistory?
    ) async throws -> String {
        switch alternative {
        case let .trimAudition(trim):
            guard let resolved = diskCut.placements.first(where: { $0.id == trim.placementID }) else {
                throw StudioError.message("This placement is no longer in the cut.")
            }
            var updated = diskEdit
            try updated.trim(
                trim.placementID,
                first: trim.inFrame,
                last: trim.outFrameExclusive - 1,
                frameCount: resolved.frameCount
            )
            try project.saveEdit(updated, replacing: diskEdit, for: scene.id)
            history?.record("review trim", from: diskEdit, to: updated)
            return "Trimmed to source frames \(trim.inFrame)–\(trim.outFrameExclusive - 1)."

        case let .unusedTake(alt):
            let choice = try await project.prepareChoice(sceneID: scene.id, shotID: alt.shotID, takeID: alt.takeID)
            // Preparing loads the movie before it reads the edit again. The note was checked against
            // `diskEdit`, so a change saved meanwhile has to be inspected before this choice is written over it.
            guard choice.original == diskEdit else {
                throw StudioError.message("The cut changed while this take was loading. Refresh the cut and review it.")
            }
            try project.commitChoice(choice)
            history?.record("review take choice", from: choice.original, to: choice.proposed)
            return "Chose \(alt.label)."

        case let .cropAudition(cropAlt):
            let updated = try applyCrop(cropAlt, to: diskEdit, cut: diskCut)
            try project.saveEdit(updated, replacing: diskEdit, for: scene.id)
            history?.record("review crop", from: diskEdit, to: updated)
            if let span = cropAlt.sourceRange {
                return "Applied \(cropAlt.crop.summary) to frames \(span.lowerBound)–\(span.upperBound - 1)."
            }
            return "Applied \(cropAlt.crop.summary)."

        case .audioAudition:
            throw StudioError.message(
                "Audio auditions preview sound without changing the saved cut. " +
                    "Use Take review → Repair dialogue line to replace soundtrack audio permanently."
            )

        case .proposedRepair:
            throw StudioError.message("A proposed repair requires separate mask and price review.")
        }
    }

    private func advanceSessionAfterAccept(noteID: UUID, detail: String, keepingBaseline: Bool) async throws {
        let afterEdit = try project.edit(for: scene.id)
        let afterCut = try await project.resolveCut(scene: scene, edit: afterEdit)
        edit = afterEdit
        cut = afterCut
        revision = try EditorialReviewRevision.digest(of: afterEdit)
        cutLoaded = false

        // An assistant review can replace the session while the cut resolves. The edit is saved either way;
        // the note it came from is found again by identity, and a new session just sees the cut has moved.
        guard let noteIndex = session.notes.firstIndex(where: { $0.id == noteID }) else {
            drift = session.baseline.diff(against: afterEdit, cut: afterCut, scene: scene)
            await playFullCut()
            return
        }
        let priorBaseline = session.baseline
        let newBaseline = try EditorialReviewBaseline.capture(edit: afterEdit, cut: afterCut, scene: scene)
        session.notes[noteIndex].decision = .accepted(detail: detail, at: Date())
        session.notes[noteIndex].baselineRevision = newBaseline.revision
        if !keepingBaseline { session.baseline = newBaseline }
        // With changes from elsewhere still to inspect, only the accepted note is rechecked.
        for idx in session.notes.indices where idx == noteIndex || !keepingBaseline {
            reanchorNote(at: idx, accepted: idx == noteIndex, from: priorBaseline, to: newBaseline, cut: afterCut)
        }
        session.updatedAt = Date()
        try project.saveEditorialReview(session, for: scene.id)
        drift = session.baseline.diff(against: afterEdit, cut: afterCut, scene: scene)
        cutLoaded = false
        await selectNote(noteID, autoplay: false)
    }

    /// One rule after an accepted edit: a note sits where the new cut plays its source frames, whether the
    /// edit moved its own placement, split it, or changed the length of an earlier one. A note whose frames
    /// the cut no longer plays is left as it was, which `staleness` reports. The accepted note follows its
    /// own change: one that covered its whole placement still does.
    private func reanchorNote(
        at idx: Int, accepted: Bool,
        from prior: EditorialReviewBaseline, to current: EditorialReviewBaseline, cut: SceneCut
    ) {
        typealias Snapshot = EditorialReviewBaseline.PlacementSnapshot
        let note = session.notes[idx]
        guard let placementID = note.placementID, var span = note.sourceRange else { return }
        let before = prior.placements.first { $0.placementID == placementID }
        let own = current.placements.first { $0.placementID == placementID }
        func holds(_ frames: Range<Int>) -> Bool {
            frames.lowerBound <= span.lowerBound && span.upperBound <= frames.upperBound
        }
        func plays(_ snap: Snapshot) -> Bool {
            (accepted || note.expectedTakeID == snap.takeID) && holds(snap.sourceRange)
        }
        var target: Snapshot?
        if accepted, let own, before?.sourceRange == span {
            target = own
        } else if let own, plays(own) {
            target = own
        } else if accepted, let before, holds(before.sourceRange) {
            // The accepted crop split the placement: its frames now belong to one of the parts it made.
            // Another note left on a split placement is not moved to a part, because its trim or crop
            // suggestions were written for the whole placement; it reports stale instead.
            target = current.placements.first { part in
                part.shotID == before.shotID && plays(part)
                    && !prior.placements.contains { $0.placementID == part.placementID }
            }
        }
        if accepted, target == nil { target = own }
        guard let target, let placed = cut.placements.first(where: { $0.id == target.placementID }) else { return }
        if accepted, !holds(target.sourceRange) || before?.sourceRange == span { span = target.sourceRange }

        let timeline = Self.timelineFrames(showing: span, in: placed)
        let slide = timeline.lowerBound - note.timelineStartFrame
        session.notes[idx].placementID = target.placementID
        session.notes[idx].expectedTakeID = target.takeID
        session.notes[idx].sourceStartFrame = span.lowerBound
        session.notes[idx].sourceEndFrameExclusive = span.upperBound
        session.notes[idx].timelineStartFrame = timeline.lowerBound
        session.notes[idx].timelineEndFrameExclusive = timeline.upperBound
        session.notes[idx].baselineRevision = current.revision
        session.notes[idx].alternatives = note.alternatives.map { $0.slid(byTimelineFrames: slide) }
    }

    /// The timeline frames over which a resolved placement shows `span` of its source frames, read through
    /// the take's measured frame times so a take at another cadence lands on the right edit frames.
    nonisolated static func timelineFrames(showing span: Range<Int>, in placed: SceneCut.Placement) -> Range<Int> {
        let whole = EditorialReviewRevision.timelineRange(of: placed)
        let frames = placed.inFrame ..< placed.outFrameExclusive
        guard span != frames else { return whole }
        let times = placed.frameTimes
        func offset(_ frame: Int) -> Int {
            guard frames.lowerBound >= 0, frames.upperBound < times.count else { return frame - frames.lowerBound }
            let first = times[frames.lowerBound].seconds, length = times[frames.upperBound].seconds - first
            guard length > 0 else { return frame - frames.lowerBound }
            return Int(((times[frame].seconds - first) / length * Double(whole.count)).rounded())
        }
        let start = min(whole.upperBound - 1, whole.lowerBound + max(0, offset(span.lowerBound)))
        return start ..< max(start + 1, min(whole.upperBound, whole.lowerBound + offset(span.upperBound)))
    }
}
