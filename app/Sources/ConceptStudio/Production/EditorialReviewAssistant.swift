import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// On-request editorial review. Reads the saved cut and the facts about its shots, then prepares a reopenable
/// `EditorialReviewSession`. Never edits the cut, never quotes a fabricated price, and never starts a render.
enum EditorialReviewAssistant {
    enum DraftAlternativeKind: String, Decodable, CaseIterable {
        case unusedTake = "unused_take"
        case crop
        case trim
        case repair
    }

    struct DraftAlternative: Decodable {
        let kind: DraftAlternativeKind
        let label: String
        let takeID: String?
        let inFrame: Int?
        let outFrameExclusive: Int?
        let cropX: Double?
        let cropY: Double?
        let cropWidth: Double?
        let cropHeight: Double?
        let repairOperation: String?
        let repairChange: String?
    }

    struct DraftNote: Decodable {
        let placementIndex: Int
        let title: String
        let body: String
        let startOffsetFrames: Int?
        let endOffsetFrames: Int?
        let alternatives: [DraftAlternative]
    }

    struct DraftReview: Decodable {
        let summary: String
        let notes: [DraftNote]

        static let schema: JSONValue = {
            func optional(_ type: String) -> JSONValue {
                .nullable(.object(["type": .string(type)]))
            }
            let string: JSONValue = .object(["type": .string("string")])
            let integer: JSONValue = .object(["type": .string("integer")])
            let alternative = JSONValue.strictObject([
                ("kind", .object([
                    "type": .string("string"),
                    "enum": .array(DraftAlternativeKind.allCases.map { .string($0.rawValue) }),
                ])),
                ("label", string),
                ("takeID", optional("string")),
                ("inFrame", optional("integer")),
                ("outFrameExclusive", optional("integer")),
                ("cropX", optional("number")),
                ("cropY", optional("number")),
                ("cropWidth", optional("number")),
                ("cropHeight", optional("number")),
                ("repairOperation", .nullable(.object([
                    "type": .string("string"),
                    "enum": .array(["region", "span", "dialogue"].map(JSONValue.string)),
                ]))),
                ("repairChange", optional("string")),
            ])
            let note = JSONValue.strictObject([
                ("placementIndex", integer),
                ("title", string),
                ("body", string),
                ("startOffsetFrames", optional("integer")),
                ("endOffsetFrames", optional("integer")),
                ("alternatives", .object(["type": .string("array"), "items": alternative])),
            ])
            return .strictObject([
                ("summary", string),
                ("notes", .object(["type": .string("array"), "items": note])),
            ])
        }()
    }

    private struct PreparedContext {
        let baseline: EditorialReviewBaseline
        let summary: String
        let unusedTakesByShot: [ShotID: [TakeRecord]]
        let chosenMediaByShot: [ShotID: TakeMedia]
    }

    struct Review {
        let session: EditorialReviewSession
        /// What the assistant could not be given.
        let leftOut: [ModelFacts.LeftOut]
    }

    @MainActor static func reviewCut(
        project: ProductionProject,
        scene: PrevisScene,
        edit: SceneEdit,
        cut: SceneCut,
        focusNote: String = "",
        contextFrames: Int = FrameGrid.fps,
        using session: StudioSession,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> Review {
        guard !edit.placements.isEmpty, edit.placements.count == cut.placements.count else {
            throw StudioError.message("Add at least one placement before asking the assistant to review the cut.")
        }
        let prepared = try prepareContext(project: project, scene: scene, edit: edit, cut: cut, focusNote: focusNote)
        let reader = CutFacts(
            film: FilmFacts(project: project, openScene: scene), scene: scene.id, cut: cut,
            shots: edit.placements.map(\.shotID)
        )
        let facts = try await session.gatherFacts(for: .reviewCut, read: reader.read)
        let result = try await session.ask(
            .reviewCut, about: [.text(prepared.summary)], knowing: facts, for: form(for: cut), film: project,
            transport: transport
        )
        let notes = result.output.notes.enumerated().map { offset, item in
            note(item, ordinal: offset + 1, edit: edit, cut: cut, prepared: prepared, contextFrames: contextFrames)
        }
        let now = Date()
        return Review(session: EditorialReviewSession(
            sessionID: UUID(),
            sceneID: scene.id,
            title: "\(scene.name) · Assistant review",
            summary: result.output.summary.trimmingCharacters(in: .whitespacesAndNewlines),
            createdAt: now,
            updatedAt: now,
            baseline: prepared.baseline,
            notes: notes
        ), leftOut: facts.leftOut)
    }

    /// Every note has to point at a moment the cut has.
    private static func form(for cut: SceneCut) -> AnswerForm<DraftReview> {
        let lengths = cut.placements.map { EditorialReviewRevision.timelineRange(of: $0).count }
        return AnswerForm(name: "EditorialCutReview", schema: DraftReview.schema) { draft in
            guard !draft.summary.isBlank else { return ["Provide a short summary of the cut review."] }
            guard !draft.notes.isEmpty else { return ["Return at least one review note."] }
            return draft.notes.compactMap { note in
                guard lengths.indices.contains(note.placementIndex) else {
                    return "There is no placement \(note.placementIndex). Use 0 to \(lengths.count - 1)."
                }
                let length = lengths[note.placementIndex]
                let start = note.startOffsetFrames ?? 0, end = note.endOffsetFrames ?? length
                return start >= 0 && start < end && end <= length ? nil
                    : "Placement \(note.placementIndex) has timeline frames 0 to \(length). “\(note.title)” points "
                    + "outside them."
            }
        }
    }

    private static func prepareContext(
        project: ProductionProject,
        scene: PrevisScene,
        edit: SceneEdit,
        cut: SceneCut,
        focusNote: String
    ) throws -> PreparedContext {
        let baseline = try EditorialReviewBaseline.capture(edit: edit, cut: cut, scene: scene)
        var lines: [String] = [
            "Scene: \(scene.name)",
            "Cut revision: \(baseline.revision)",
            "Total edit frames (24 fps): \(EditorialReviewRevision.totalFrames(of: cut))",
            "Placements in playback order (0-based placementIndex):",
        ]
        var unusedTakesByShot: [ShotID: [TakeRecord]] = [:]
        var chosenMediaByShot: [ShotID: TakeMedia] = [:]

        for (index, pair) in zip(edit.placements, cut.placements).enumerated() {
            let (saved, resolved) = pair
            let chosenID = edit.chosenTakeByShot[saved.shotID]
            let allTakes = (try? project.readableTakes(sceneID: scene.id, shotID: saved.shotID).takes) ?? []
            let delivered = allTakes.filter { $0.completedMovie != nil }
            let unused = delivered.filter { $0.id.uuidString != chosenID }
            unusedTakesByShot[saved.shotID] = unused
            let chosenTake = chosenID.flatMap { id in delivered.first { $0.id.uuidString == id } }
            chosenMediaByShot[saved.shotID] = chosenTake?.completedMovie?.media

            lines.append(placementSummaryLine(
                index: index,
                saved: saved,
                resolved: resolved,
                timeline: EditorialReviewRevision.timelineRange(of: resolved),
                chosenID: chosenID,
                chosenTake: chosenTake,
                unused: unused
            ))
        }
        let trimmedFocus = focusNote.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedFocus.isEmpty { lines.append("Director focus: \(trimmedFocus)") }
        return PreparedContext(
            baseline: baseline, summary: lines.joined(separator: "\n"), unusedTakesByShot: unusedTakesByShot,
            chosenMediaByShot: chosenMediaByShot
        )
    }

    private static func placementSummaryLine(
        index: Int,
        saved: SceneEdit.Placement,
        resolved: SceneCut.Placement,
        timeline: Range<Int>,
        chosenID: String?,
        chosenTake: TakeRecord?,
        unused: [TakeRecord]
    ) -> String {
        var row = "[\(index)] placementID=\(saved.placementID.uuidString) shot=\"\(resolved.name)\" " +
            "sourceFrames=\(resolved.inFrame)..<\(resolved.outFrameExclusive) (of \(resolved.frameCount)) " +
            "timelineFrames=\(timeline.lowerBound)..<\(timeline.upperBound)"
        if let crop = saved.crop {
            row += " showsPart=x \(crop.x), y \(crop.y), width \(crop.width), height \(crop.height)"
        }
        if let chosenID { row += " chosenTakeID=\(chosenID)" }
        if !unused.isEmpty {
            let list = unused.map { take in
                let frames = take.completedMovie?.media?.frameCount ?? 0
                let name = take.runName ?? String(take.id.uuidString.prefix(8))
                return "\(take.id.uuidString) (\(name), \(frames)f)"
            }.joined(separator: ", ")
            row += " unusedTakes=[\(list)]"
        }
        let shotPrompt = chosenTake?.request.reviewedPrompt ?? ""
        if !shotPrompt.isEmpty { row += " prompt=\"\(shotPrompt)\"" }
        return row
    }

    private static func note(
        _ item: DraftNote,
        ordinal: Int,
        edit: SceneEdit,
        cut: SceneCut,
        prepared: PreparedContext,
        contextFrames: Int
    ) -> EditorialReviewNote {
        let saved = edit.placements[item.placementIndex]
        let resolved = cut.placements[item.placementIndex]
        let timeline = EditorialReviewRevision.timelineRange(of: resolved)
        let chosenID = edit.chosenTakeByShot[saved.shotID]
        let unused = prepared.unusedTakesByShot[saved.shotID] ?? []

        let localStart = item.startOffsetFrames ?? 0, localEnd = item.endOffsetFrames ?? timeline.count
        let source = sourceFrames(showing: localStart ..< localEnd, of: timeline.count, in: resolved)
        let sourceStart = source.lowerBound, sourceEnd = source.upperBound

        let alternatives = item.alternatives.compactMap { alt in
            convertAlternative(
                alt,
                saved: saved,
                resolved: resolved,
                chosenID: chosenID,
                chosenMedia: prepared.chosenMediaByShot[saved.shotID],
                unused: unused,
                defaultSourceRange: sourceStart ..< sourceEnd
            )
        }
        return EditorialReviewNote(
            id: UUID(),
            ordinal: ordinal,
            title: item.title.trimmingCharacters(in: .whitespacesAndNewlines),
            body: item.body.trimmingCharacters(in: .whitespacesAndNewlines),
            placementID: saved.placementID,
            shotID: saved.shotID,
            expectedTakeID: chosenID,
            timelineStartFrame: timeline.lowerBound + localStart,
            timelineEndFrameExclusive: timeline.lowerBound + localEnd,
            contextBeforeFrames: contextFrames,
            contextAfterFrames: contextFrames,
            sourceStartFrame: sourceStart,
            sourceEndFrameExclusive: sourceEnd,
            alternatives: alternatives,
            decision: .pending,
            baselineRevision: prepared.baseline.revision
        )
    }

    /// The source frames a placement shows over `offsets`, counted in timeline frames from its start. A take
    /// at another cadence does not advance one source frame per timeline frame, so read its measured times.
    static func sourceFrames(
        showing offsets: Range<Int>, of timelineCount: Int, in resolved: SceneCut.Placement
    ) -> Range<Int> {
        let frames = resolved.inFrame ..< resolved.outFrameExclusive
        let times = resolved.frameTimes
        guard timelineCount > 0, resolved.inFrame >= 0, resolved.outFrameExclusive < times.count else {
            let start = max(frames.lowerBound, min(frames.upperBound - 1, frames.lowerBound + offsets.lowerBound))
            return start ..< max(start + 1, min(frames.upperBound, frames.lowerBound + offsets.upperBound))
        }
        // The take's own clock from its in-point to its out-point. A finished placement's `range` belongs to
        // the finished movie, which starts at zero and may run at another cadence.
        let first = times[frames.lowerBound].seconds, length = times[frames.upperBound].seconds - first
        func instant(_ offset: Int) -> Double {
            first + length * Double(offset) / Double(timelineCount)
        }
        // Half a millisecond allows for frame times a container rounded.
        let start = frames.last { times[$0].seconds <= instant(offsets.lowerBound) + 0.0005 } ?? frames.lowerBound
        let end = frames.first { times[$0].seconds >= instant(offsets.upperBound) - 0.0005 } ?? frames.upperBound
        return start ..< max(start + 1, end)
    }

    private static func convertAlternative(
        _ alt: DraftAlternative,
        saved: SceneEdit.Placement,
        resolved: SceneCut.Placement,
        chosenID: String?,
        chosenMedia: TakeMedia?,
        unused: [TakeRecord],
        defaultSourceRange: Range<Int>
    ) -> EditorialAlternative? {
        let label = alt.label.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !label.isEmpty else { return nil }
        switch alt.kind {
        case .unusedTake:
            guard let rawID = alt.takeID, let takeUUID = UUID(uuidString: rawID),
                  let match = unused.first(where: { $0.id == takeUUID }),
                  let media = match.completedMovie?.media else { return nil }
            // With no frames named, compare the moments the placement plays, as choosing the take would keep.
            let matching = TakeChoice.matching(
                resolved.inFrame ..< resolved.outFrameExclusive, of: chosenMedia, in: media
            )
            let start = max(0, min(alt.inFrame ?? matching.lowerBound, max(0, media.frameCount - 1)))
            let end = max(start + 1, min(alt.outFrameExclusive ?? matching.upperBound, media.frameCount))
            return .unusedTake(.init(
                id: UUID(),
                label: label,
                shotID: saved.shotID,
                takeID: takeUUID,
                sourceStartFrame: start,
                sourceEndFrameExclusive: end
            ))
        case .crop:
            let crop = SceneCrop(
                x: alt.cropX ?? 0.1,
                y: alt.cropY ?? 0.1,
                width: alt.cropWidth ?? 0.8,
                height: alt.cropHeight ?? 0.8
            )
            guard crop.isValid, !crop.isIdentity else { return nil }
            let start = alt.inFrame.map { max(resolved.inFrame, min(resolved.outFrameExclusive - 1, $0)) }
            let end = alt.outFrameExclusive.map {
                max((start ?? resolved.inFrame) + 1, min(resolved.outFrameExclusive, $0))
            }
            return .cropAudition(.init(
                id: UUID(),
                label: label,
                placementID: saved.placementID,
                sourceStartFrame: start,
                sourceEndFrameExclusive: end,
                crop: crop
            ))
        case .trim:
            guard let inFrame = alt.inFrame, let outFrame = alt.outFrameExclusive,
                  inFrame >= 0, outFrame > inFrame, outFrame <= resolved.frameCount else { return nil }
            return .trimAudition(.init(
                id: UUID(),
                label: label,
                placementID: saved.placementID,
                inFrame: inFrame,
                outFrameExclusive: outFrame
            ))
        case .repair:
            guard let chosenUUID = chosenID.flatMap(UUID.init(uuidString:)),
                  let change = alt.repairChange?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !change.isEmpty else { return nil }
            let op: TakeRepair.Operation = switch alt.repairOperation {
            case "span": .span
            case "dialogue": .dialogue
            default: .region
            }
            let start = max(
                resolved.inFrame,
                min(resolved.outFrameExclusive - 1, alt.inFrame ?? defaultSourceRange.lowerBound)
            )
            let end = max(
                start + 1,
                min(resolved.outFrameExclusive, alt.outFrameExclusive ?? defaultSourceRange.upperBound)
            )
            return .proposedRepair(.init(
                id: UUID(),
                label: label,
                placementID: saved.placementID,
                shotID: saved.shotID,
                takeID: chosenUUID,
                operation: op,
                sourceStartFrame: start,
                sourceEndFrameExclusive: end,
                change: change,
                region: nil
            ))
        }
    }
}
