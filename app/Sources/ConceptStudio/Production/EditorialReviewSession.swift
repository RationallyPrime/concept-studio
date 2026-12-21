import ConceptCore
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia

/// Matches the CLI's canonical scene edit revision: lowercase SHA-256 hex of `SceneEdit` encoded with sorted keys.
enum EditorialReviewRevision {
    static func digest(of edit: SceneEdit) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(edit)
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Convert a resolved `SceneCut.Placement` to half-open 24 fps timeline frames, matching `SceneCut`'s edit grid.
    static func timelineRange(of placement: SceneCut.Placement) -> Range<Int> {
        let fps = Int32(FrameGrid.fps)
        let start = Int(placement.offset.convertScale(fps, method: .roundHalfAwayFromZero).value)
        let length = max(1, Int(placement.duration.convertScale(fps, method: .roundHalfAwayFromZero).value))
        return start ..< (start + length)
    }

    /// Total frames in the resolved cut on the 24 fps edit grid.
    static func totalFrames(of cut: SceneCut) -> Int {
        let fps = Int32(FrameGrid.fps)
        return max(0, Int(cut.duration.convertScale(fps, method: .roundHalfAwayFromZero).value))
    }

    static func timecode(frame: Int) -> String {
        let clamped = max(0, frame)
        let seconds = clamped / FrameGrid.fps
        return String(format: "%02d:%02d.%02d", seconds / 60, seconds % 60, clamped % FrameGrid.fps)
    }

    /// The same readout on a movie's own clock: whole seconds, then how many of its frames into that second.
    /// `starts` is when each frame starts, counted from the first; the frame after the last is at `end`.
    static func timecode(frame: Int, startingAt starts: [Double], endingAt end: Double) -> String {
        let clamped = min(max(0, frame), starts.count)
        // Half a millisecond allows for frame times a container rounded.
        let seconds = Int(((clamped < starts.count ? starts[clamped] : end) + 0.0005).rounded(.down))
        let first = starts.firstIndex { $0 >= Double(seconds) - 0.0005 } ?? clamped
        return String(format: "%02d:%02d.%02d", seconds / 60, seconds % 60, max(0, clamped - first))
    }
}

/// Snapshot of the saved cut when an editorial review session was prepared or refreshed.
struct EditorialReviewBaseline: Codable, Equatable {
    struct PlacementSnapshot: Codable, Equatable, Identifiable {
        let placementID: UUID
        let shotID: ShotID
        let shotName: String
        let takeID: String?
        let inFrame: Int
        let outFrameExclusive: Int
        let frameCount: Int
        let timelineStartFrame: Int
        let timelineEndFrameExclusive: Int
        var crop: SceneCrop?

        var id: UUID {
            placementID
        }

        var sourceRange: Range<Int> {
            inFrame ..< outFrameExclusive
        }

        var timelineRange: Range<Int> {
            timelineStartFrame ..< timelineEndFrameExclusive
        }
    }

    let revision: String
    let loudness: LoudnessTarget?
    let sceneFinish: SceneFinish.Settings?
    let placements: [PlacementSnapshot]

    static func capture(edit: SceneEdit, cut: SceneCut, scene: PrevisScene) throws -> Self {
        let revision = try EditorialReviewRevision.digest(of: edit)
        let shots = Dictionary(scene.shots.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let snapshots = zip(edit.placements, cut.placements).map { saved, resolved in
            let timeline = EditorialReviewRevision.timelineRange(of: resolved)
            return PlacementSnapshot(
                placementID: saved.placementID,
                shotID: saved.shotID,
                shotName: shots[saved.shotID] ?? resolved.name,
                takeID: edit.chosenTakeByShot[saved.shotID],
                inFrame: resolved.inFrame,
                outFrameExclusive: resolved.outFrameExclusive,
                frameCount: resolved.frameCount,
                timelineStartFrame: timeline.lowerBound,
                timelineEndFrameExclusive: timeline.upperBound,
                crop: saved.crop
            )
        }
        return Self(
            revision: revision,
            loudness: edit.loudness,
            sceneFinish: edit.sceneFinish,
            placements: snapshots
        )
    }

    func diff(against currentEdit: SceneEdit, cut: SceneCut, scene: PrevisScene) -> EditorialCutDrift {
        let currentRevision = (try? EditorialReviewRevision.digest(of: currentEdit)) ?? ""
        if currentRevision == revision {
            return EditorialCutDrift(baselineRevision: revision, currentRevision: currentRevision, changes: [])
        }
        let currentBaseline = (try? Self.capture(edit: currentEdit, cut: cut, scene: scene))
        let currentPlacements = currentBaseline?.placements ?? []
        var changes: [String] = []

        let oldByID = Dictionary(uniqueKeysWithValues: placements.map { ($0.placementID, $0) })
        let newByID = Dictionary(uniqueKeysWithValues: currentPlacements.map { ($0.placementID, $0) })

        for (index, old) in placements.enumerated() {
            guard let now = newByID[old.placementID] else {
                changes.append("Placement \(index + 1) (\(old.shotName)) was removed from the cut.")
                continue
            }
            if old.takeID != now.takeID {
                changes.append("Chosen take changed for \(old.shotName) (placement \(index + 1)).")
            }
            if old.inFrame != now.inFrame || old.outFrameExclusive != now.outFrameExclusive {
                changes.append(
                    "\(old.shotName) (placement \(index + 1)) trim moved from " +
                        "frames \(old.inFrame)–\(old.outFrameExclusive - 1) to " +
                        "\(now.inFrame)–\(now.outFrameExclusive - 1)."
                )
            }
            if old.crop != now.crop {
                changes.append("\(old.shotName) (placement \(index + 1)) framing crop changed.")
            }
        }
        for (index, now) in currentPlacements.enumerated() where oldByID[now.placementID] == nil {
            changes.append("Placement \(index + 1) (\(now.shotName)) was added to the cut.")
        }
        let oldOrder = placements.map(\.placementID).filter { newByID[$0] != nil }
        let newOrder = currentPlacements.map(\.placementID).filter { oldByID[$0] != nil }
        if oldOrder != newOrder {
            changes.append("Placement order in the cut changed.")
        }
        if loudness != currentEdit.loudness {
            changes.append("Scene loudness target changed.")
        }
        if sceneFinish != currentEdit.sceneFinish {
            changes.append("Scene finishing setting changed.")
        }
        if changes.isEmpty {
            changes.append("The saved cut revision changed since this review was prepared.")
        }
        return EditorialCutDrift(baselineRevision: revision, currentRevision: currentRevision, changes: changes)
    }
}

struct EditorialCutDrift: Equatable {
    let baselineRevision: String
    let currentRevision: String
    let changes: [String]

    var isStale: Bool {
        baselineRevision != currentRevision
    }
}

struct EditorialNoteStaleness: Equatable {
    let reasons: [String]
    var isStale: Bool {
        !reasons.isEmpty
    }

    static let current = EditorialNoteStaleness(reasons: [])
}

/// Independent per-note decision stored in `review.json` (never mutates `scene.json` unless accepted).
enum EditorialNoteDecision: Codable, Equatable {
    case pending
    case accepted(detail: String, at: Date)
    case revised(note: String, at: Date)
    case dismissed(at: Date)

    var label: String {
        switch self {
        case .pending: "Proposed"
        case .accepted: "Approved edit"
        case .revised: "Revised"
        case .dismissed: "Dismissed"
        }
    }

    var isResolved: Bool {
        if case .pending = self { return false }
        return true
    }
}

/// An alternative comparison, local reversible audition, or render-requiring repair proposal attached to a review note.
enum EditorialAlternative: Codable, Equatable, Identifiable {
    struct UnusedTake: Codable, Equatable {
        let id: UUID
        let label: String
        let shotID: ShotID
        let takeID: UUID
        /// Optional half-open source frame range inside the alternate take.
        let sourceStartFrame: Int?
        let sourceEndFrameExclusive: Int?

        var sourceRange: Range<Int>? {
            guard let start = sourceStartFrame, let end = sourceEndFrameExclusive, start >= 0, end > start else {
                return nil
            }
            return start ..< end
        }
    }

    struct CropAudition: Codable, Equatable {
        let id: UUID
        let label: String
        let placementID: UUID
        /// Optional half-open source frame range within the placement to crop. Nil applies to the full placement.
        let sourceStartFrame: Int?
        let sourceEndFrameExclusive: Int?
        let crop: SceneCrop

        var sourceRange: Range<Int>? {
            guard let start = sourceStartFrame, let end = sourceEndFrameExclusive, start >= 0, end > start else {
                return nil
            }
            return start ..< end
        }
    }

    struct TrimAudition: Codable, Equatable {
        let id: UUID
        let label: String
        let placementID: UUID
        let inFrame: Int
        let outFrameExclusive: Int

        var sourceRange: Range<Int> {
            inFrame ..< outFrameExclusive
        }
    }

    struct AudioAudition: Codable, Equatable {
        let id: UUID
        let label: String
        /// Project-relative path to a local audio recording inside the production folder.
        let relativeAudioPath: String
        /// 24 fps timeline frame where the audition audio starts relative to the cut.
        let timelineStartFrame: Int
        /// Duration of the audition audio in 24 fps frames.
        let durationFrames: Int
        /// When true, mutes the cut's audio while auditioning so the director hears the replacement cleanly.
        let muteCutAudio: Bool

        /// Half-open 24 fps timeline frames over which the audition audio sounds.
        var timelineRange: Range<Int> {
            timelineStartFrame ..< timelineStartFrame + max(1, durationFrames)
        }
    }

    struct ProposedRepair: Codable, Equatable {
        let id: UUID
        let label: String
        let placementID: UUID
        let shotID: ShotID
        let takeID: UUID
        let operation: TakeRepair.Operation
        let sourceStartFrame: Int
        let sourceEndFrameExclusive: Int
        let change: String
        let region: RepairRegion?

        var sourceRange: Range<Int> {
            sourceStartFrame ..< sourceEndFrameExclusive
        }

        /// A repair is priced for frames the placement still plays from the take it was proposed on. Read the
        /// saved cut again before queuing: it may have been trimmed or re-chosen since the review opened.
        @MainActor func requireCurrent(in project: ProductionProject, sceneID: SceneID) throws {
            let edit = try project.edit(for: sceneID)
            guard let place = edit.placements.first(where: { $0.placementID == placementID }),
                  edit.chosenTakeByShot[place.shotID] == takeID.uuidString,
                  (place.inFrame ?? 0) <= sourceStartFrame,
                  place.outFrameExclusive.map({ $0 >= sourceEndFrameExclusive }) ?? true else {
                throw StudioError.message("The cut or chosen take changed. Reopen the review note before repairing.")
            }
        }
    }

    case unusedTake(UnusedTake)
    case cropAudition(CropAudition)
    case trimAudition(TrimAudition)
    case audioAudition(AudioAudition)
    case proposedRepair(ProposedRepair)

    var id: UUID {
        switch self {
        case let .unusedTake(value): value.id
        case let .cropAudition(value): value.id
        case let .trimAudition(value): value.id
        case let .audioAudition(value): value.id
        case let .proposedRepair(value): value.id
        }
    }

    var label: String {
        switch self {
        case let .unusedTake(value): value.label
        case let .cropAudition(value): value.label
        case let .trimAudition(value): value.label
        case let .audioAudition(value): value.label
        case let .proposedRepair(value): value.label
        }
    }

    var requiresRender: Bool {
        if case .proposedRepair = self { return true }
        return false
    }

    /// The placement a trim, crop or repair was written for. Take comparisons and sound auditions have none.
    var placementID: UUID? {
        switch self {
        case let .cropAudition(value): value.placementID
        case let .trimAudition(value): value.placementID
        case let .proposedRepair(value): value.placementID
        case .unusedTake, .audioAudition: nil
        }
    }

    /// The same alternative after its note moved along the timeline. Only a sound audition is cued in
    /// timeline frames; the others point at source frames, which do not move.
    func slid(byTimelineFrames delta: Int) -> Self {
        guard delta != 0, case let .audioAudition(audio) = self else { return self }
        return .audioAudition(.init(
            id: audio.id, label: audio.label, relativeAudioPath: audio.relativeAudioPath,
            timelineStartFrame: audio.timelineStartFrame + delta, durationFrames: audio.durationFrames,
            muteCutAudio: audio.muteCutAudio
        ))
    }

    var kindTag: String {
        switch self {
        case .unusedTake: "Unused take · $0"
        case .cropAudition: "Crop audition · $0"
        case .trimAudition: "Trim audition · $0"
        case .audioAudition: "Sound audition · $0"
        case .proposedRepair: "Proposed repair · Needs render"
        }
    }
}

/// One timecoded editorial review note anchored to a moment in the cut.
struct EditorialReviewNote: Codable, Equatable, Identifiable {
    let id: UUID
    var ordinal: Int
    var title: String
    var body: String
    var placementID: UUID?
    var shotID: ShotID?
    var expectedTakeID: String?
    /// Half-open 24 fps timeline frame span of the noted moment itself.
    var timelineStartFrame: Int
    var timelineEndFrameExclusive: Int
    /// Pre- and post-roll context in 24 fps frames played around the note.
    var contextBeforeFrames: Int
    var contextAfterFrames: Int
    /// Half-open source frame range inside the placement's take, when anchored to a specific placement span.
    var sourceStartFrame: Int?
    var sourceEndFrameExclusive: Int?
    var alternatives: [EditorialAlternative]
    var decision: EditorialNoteDecision
    /// Cut revision this note was authored or last re-verified against.
    var baselineRevision: String

    var timelineRange: Range<Int> {
        let start = max(0, timelineStartFrame)
        let end = max(start + 1, timelineEndFrameExclusive)
        return start ..< end
    }

    var sourceRange: Range<Int>? {
        guard let start = sourceStartFrame, let end = sourceEndFrameExclusive, start >= 0, end > start else {
            return nil
        }
        return start ..< end
    }

    var hasProposedRepair: Bool {
        alternatives.contains(where: \.requiresRender)
    }

    var statusLabel: String {
        if case .pending = decision, hasProposedRepair {
            return "Proposed repair"
        }
        return decision.label
    }

    /// The playable timeline window including context on both sides, clamped to `[0, cutFrameCount)`.
    func playbackWindow(cutFrameCount: Int) -> Range<Int> {
        let total = max(1, cutFrameCount)
        let start = max(0, min(total - 1, timelineStartFrame - max(0, contextBeforeFrames)))
        let end = max(start + 1, min(total, timelineEndFrameExclusive + max(0, contextAfterFrames)))
        return start ..< end
    }

    /// Check whether the placement, chosen take, or source frames this note references moved in `currentEdit`.
    func staleness(
        against currentEdit: SceneEdit,
        cut: SceneCut,
        baseline: EditorialReviewBaseline
    ) -> EditorialNoteStaleness {
        let currentRevision = (try? EditorialReviewRevision.digest(of: currentEdit)) ?? ""
        if currentRevision == baselineRevision {
            return .current
        }
        var reasons: [String] = []
        if let placementID {
            guard let currentPlacement = currentEdit.placements.first(where: { $0.placementID == placementID }),
                  let resolved = cut.placements.first(where: { $0.id == placementID }) else {
                return EditorialNoteStaleness(reasons: ["The placement this note refers to is no longer in the cut."])
            }
            let currentTake = currentEdit.chosenTakeByShot[currentPlacement.shotID]
            if let expectedTakeID, currentTake != expectedTakeID {
                reasons.append("The chosen take for this shot changed since review.")
            }
            if let prior = baseline.placements.first(where: { $0.placementID == placementID }) {
                if prior.inFrame != resolved.inFrame || prior.outFrameExclusive != resolved.outFrameExclusive {
                    reasons.append(
                        "This placement’s trim moved from frames \(prior.inFrame)–\(prior.outFrameExclusive - 1) " +
                            "to \(resolved.inFrame)–\(resolved.outFrameExclusive - 1)."
                    )
                }
                if prior.crop != currentPlacement.crop {
                    reasons.append("This placement’s framing crop changed since review.")
                }
            }
            if let range = sourceRange,
               range.lowerBound < resolved.inFrame || range.upperBound > resolved.outFrameExclusive {
                reasons.append(
                    "Noted source frames \(range.lowerBound)–\(range.upperBound - 1) fall outside the current trim " +
                        "(\(resolved.inFrame)–\(resolved.outFrameExclusive - 1))."
                )
            }
        } else if currentRevision != baselineRevision {
            reasons.append("The cut moved since this note was prepared.")
        }
        return EditorialNoteStaleness(reasons: reasons)
    }
}

/// A reopenable editorial review session stored beside the scene in `scenes/<sceneID>/review.json`.
/// Never modifies `scene.json` or any take receipt until the director explicitly accepts a suggestion.
struct EditorialReviewSession: Codable, Equatable, Identifiable {
    var version = 1
    let sessionID: UUID
    let sceneID: SceneID
    var title: String
    var summary: String
    let createdAt: Date
    var updatedAt: Date
    var baseline: EditorialReviewBaseline
    var notes: [EditorialReviewNote]

    var id: UUID {
        sessionID
    }

    /// Build a zero-cost local review session directly from the saved cut and delivered unused takes.
    static func builtFromCut(
        project: ProductionProject,
        scene: PrevisScene,
        edit: SceneEdit,
        cut: SceneCut,
        contextFrames: Int = FrameGrid.fps
    ) throws -> Self {
        let baseline = try EditorialReviewBaseline.capture(edit: edit, cut: cut, scene: scene)
        let now = Date()
        var notes: [EditorialReviewNote] = []

        for (index, pair) in zip(edit.placements, cut.placements).enumerated() {
            let (saved, resolved) = pair
            let timeline = EditorialReviewRevision.timelineRange(of: resolved)
            let chosenID = edit.chosenTakeByShot[saved.shotID]
            let takes = (try? project.readableTakes(sceneID: scene.id, shotID: saved.shotID).takes) ?? []
            var alternatives: [EditorialAlternative] = []
            let chosenMedia = takes.first { $0.id.uuidString == chosenID }?.completedMovie?.media
            for (takeIndex, take) in takes.enumerated() where take.completedMovie != nil {
                guard take.id.uuidString != chosenID else { continue }
                let takeLabel = take.runName.map { "Take \(takeIndex + 1) · \($0)" } ?? "Take \(takeIndex + 1)"
                // Compare the moments the placement plays, which is also what accepting this take would keep.
                let altFrames = take.completedMovie?.media.map { media in
                    TakeChoice.matching(resolved.inFrame ..< resolved.outFrameExclusive, of: chosenMedia, in: media)
                }
                alternatives.append(.unusedTake(.init(
                    id: UUID(),
                    label: "Compare \(takeLabel)",
                    shotID: saved.shotID,
                    takeID: take.id,
                    sourceStartFrame: altFrames?.lowerBound,
                    sourceEndFrameExclusive: altFrames?.upperBound
                )))
            }

            let detail: String
            let sourceText = "source frames \(resolved.inFrame)–\(resolved.outFrameExclusive - 1)"
            let cutText = "timeline \(timeline.lowerBound)–\(timeline.upperBound - 1)"
            if alternatives.isEmpty {
                detail = "Placement \(index + 1) uses \(sourceText) at \(cutText)."
            } else {
                let count = alternatives.count
                let noun = count == 1 ? "take is" : "takes are"
                detail = "Placement \(index + 1) uses \(sourceText) at \(cutText). " +
                    "\(count) unused \(noun) ready to compare."
            }

            notes.append(EditorialReviewNote(
                id: UUID(),
                ordinal: index + 1,
                title: resolved.name,
                body: detail,
                placementID: saved.placementID,
                shotID: saved.shotID,
                expectedTakeID: chosenID,
                timelineStartFrame: timeline.lowerBound,
                timelineEndFrameExclusive: timeline.upperBound,
                contextBeforeFrames: contextFrames,
                contextAfterFrames: contextFrames,
                sourceStartFrame: resolved.inFrame,
                sourceEndFrameExclusive: resolved.outFrameExclusive,
                alternatives: alternatives,
                decision: .pending,
                baselineRevision: baseline.revision
            ))
        }

        return Self(
            sessionID: UUID(),
            sceneID: scene.id,
            title: "\(scene.name) · Review",
            summary: "Review each placement with surrounding context, loop or slow to half speed, " +
                "and compare unused takes without changing the saved cut.",
            createdAt: now,
            updatedAt: now,
            baseline: baseline,
            notes: notes
        )
    }
}

extension ProductionProject {
    func reviewURL(for sceneID: SceneID) -> URL {
        editURL(for: sceneID).deletingLastPathComponent().appendingPathComponent("review.json")
    }

    func editorialReview(for sceneID: SceneID) throws -> EditorialReviewSession? {
        try requireNotBroken(sceneID)
        let url = reviewURL(for: sceneID)
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        let session = try decoder.decode(EditorialReviewSession.self, from: Data(contentsOf: url))
        guard session.version == 1, session.sceneID == sceneID else {
            throw StudioError.message("The saved editorial review belongs to another version or scene.")
        }
        return session
    }

    func saveEditorialReview(_ session: EditorialReviewSession, for sceneID: SceneID) throws {
        try requireWritableScene(sceneID)
        guard session.sceneID == sceneID else {
            throw StudioError.message("The editorial review does not match this scene.")
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try AtomicFile.write(encoder.encode(session), to: reviewURL(for: sceneID))
    }
}
