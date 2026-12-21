import PrevisCore
import SwiftUI

/// Renders one timecoded editorial review note card with playback/audition buttons,
/// repair cost disclosure, independent accept/revise/dismiss controls, and Director's Note links.
struct EditorialReviewNoteCard: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let engine: EditorialReviewEngine
    let note: EditorialReviewNote
    let onOpenDirectorNote: (UUID) -> Void
    let onOpenTakeReview: (Shot, [TakeRecord], UUID) -> Void
    let onOpenRepair: (EditorialAlternative.ProposedRepair) -> Void

    @State private var revising = false
    @State private var revisionDraft = ""

    var body: some View {
        let stale = engine.staleness(for: note)
        PrintPanel {
            VStack(alignment: .leading, spacing: 10) {
                headerRow(stale: stale)
                Text(note.title).font(.headline).foregroundStyle(InstantPrint.ink)
                Text(note.body).font(.callout).foregroundStyle(InstantPrint.inkSecondary)
                if stale.isStale { staleDetails(stale) }
                playbackButtons
                ForEach(note.alternatives) { alt in
                    alternativeRow(alt, stale: stale)
                }
                decisionFooter
            }
        }
    }

    private func headerRow(stale: EditorialNoteStaleness) -> some View {
        HStack(alignment: .firstTextBaseline) {
            // Where the loaded cut plays the note, which an edit made elsewhere may have moved.
            let start = engine.located(note).timelineStartFrame
            Text("\(EditorialReviewRevision.timecode(frame: start))  ·  Note \(note.ordinal)")
                .font(.caption.bold().monospacedDigit())
                .foregroundStyle(InstantPrint.inkSecondary)
            Spacer()
            statusChip(stale: stale)
        }
    }

    private func staleDetails(_ stale: EditorialNoteStaleness) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(stale.reasons.enumerated()), id: \.offset) { _, reason in
                Label(reason, systemImage: "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(InstantPrint.attentionText)
            }
        }
    }

    private var playbackButtons: some View {
        let isNoteActive = engine.activeMode == .noteInCut(noteID: note.id)
        return ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button("In the cut") {
                    Task { await engine.selectNote(note.id, autoplay: true) }
                }
                .buttonStyle(InkSegmentStyle(selected: isNoteActive))

                ForEach(note.alternatives) { alt in
                    let selected = engine.activeMode == .alternative(noteID: note.id, alternativeID: alt.id)
                    Button(alt.label) {
                        Task { await engine.selectAlternative(alt.id, in: note.id, autoplay: true) }
                    }
                    .buttonStyle(InkSegmentStyle(selected: selected))
                }
            }
        }
    }

    @ViewBuilder
    private var decisionFooter: some View {
        if revising {
            VStack(alignment: .leading, spacing: 6) {
                TextField("Revised editorial direction", text: $revisionDraft, axis: .vertical)
                    .lineLimit(2 ... 4)
                    .textFieldStyle(.roundedBorder)
                HStack {
                    Button("Save revision") {
                        do {
                            try engine.revise(noteID: note.id, text: revisionDraft)
                            revising = false
                        } catch { session.errorMessage = StudioSession.describe(error) }
                    }
                    .buttonStyle(.borderedProminent)
                    Button("Cancel") { revising = false }
                }
            }
        } else {
            HStack(spacing: 10) {
                if case let .accepted(detail, _) = note.decision {
                    Label(detail, systemImage: "checkmark.circle.fill")
                        .font(.caption)
                        .foregroundStyle(InstantPrint.demo)
                }
                Spacer()
                if note.decision.isResolved {
                    Button("Reopen") {
                        do { try engine.reopen(noteID: note.id) } catch {
                            session.errorMessage = StudioSession.describe(error)
                        }
                    }
                    .controlSize(.small)
                } else {
                    Button("Revise") {
                        revisionDraft = note.body
                        revising = true
                    }
                    .controlSize(.small)
                    Button("Dismiss") {
                        do { try engine.dismiss(noteID: note.id) } catch {
                            session.errorMessage = StudioSession.describe(error)
                        }
                    }
                    .controlSize(.small)
                }
                if let placementID = note.placementID {
                    Button("Director’s note…") { onOpenDirectorNote(placementID) }
                        .controlSize(.small)
                }
                if let target = takeReviewLink {
                    Button("Take review…") { onOpenTakeReview(target.shot, target.takes, target.selected) }
                        .controlSize(.small)
                }
            }
        }
    }

    private var takeReviewLink: (shot: Shot, takes: [TakeRecord], selected: UUID)? {
        guard let shotID = note.shotID,
              let shot = scene.shots.first(where: { $0.id == shotID }),
              let takes = try? project.readableTakes(sceneID: scene.id, shotID: shotID).takes,
              let chosen = engine.edit.chosenTakeByShot[shotID].flatMap(UUID.init(uuidString:))
              ?? takes.first(where: { $0.completedMovie != nil })?.id else { return nil }
        return (shot, takes, chosen)
    }

    private func alternativeRow(_ alt: EditorialAlternative, stale: EditorialNoteStaleness) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(alt.kindTag)
                    .font(.caption.bold())
                    .foregroundStyle(alt.requiresRender ? InstantPrint.attentionText : InstantPrint.inkSecondary)
                Spacer()
                alternativeAction(alt, stale: stale)
            }
            if case let .proposedRepair(repair) = alt {
                repairDetails(repair)
            }
        }
        .padding(8)
        .background(
            alt.requiresRender ? InstantPrint.attentionWash : InstantPrint.ground,
            in: RoundedRectangle(cornerRadius: 5)
        )
    }

    @ViewBuilder
    private func alternativeAction(_ alt: EditorialAlternative, stale: EditorialNoteStaleness) -> some View {
        switch alt {
        case .unusedTake, .cropAudition, .trimAudition:
            Button("Accept") {
                Task {
                    do {
                        try await engine.accept(
                            alternativeID: alt.id,
                            in: note.id,
                            history: session.editHistory(for: scene.id)
                        )
                    } catch { session.errorMessage = StudioSession.describe(error) }
                }
            }
            .controlSize(.small)
            .disabled(stale.isStale)
        case .audioAudition:
            Text("Audition only · saved cut unchanged")
                .font(.caption)
                .foregroundStyle(InstantPrint.inkSecondary)
        case let .proposedRepair(repair):
            Button("Review repair & price…") { onOpenRepair(repair) }
                .controlSize(.small)
                .disabled(stale.isStale)
        }
    }

    private func repairDetails(_ repair: EditorialAlternative.ProposedRepair) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(
                "Marked source frames \(repair.sourceStartFrame)–\(repair.sourceEndFrameExclusive - 1) · " +
                    repair.change
            )
            .font(.caption)
            .foregroundStyle(InstantPrint.ink)
            if let take = try? project.take(sceneID: scene.id, shotID: repair.shotID, id: repair.takeID) {
                let attempts = (try? project.readableTakes(sceneID: scene.id, shotID: repair.shotID).takes) ?? []
                Text(TakeRepair.priceBasis(
                    attempts: attempts,
                    parent: take,
                    operation: repair.operation,
                    frames: repair.sourceRange,
                    quote: ProductionOperationQuote(rental: session.compute.rental)
                ))
                .font(.caption)
                .foregroundStyle(InstantPrint.inkSecondary)
                if let media = take.completedMovie?.media {
                    RevisionScopeView(scope: .repair(repair.operation, frames: repair.sourceRange, media: media))
                }
            }
        }
    }

    private func statusChip(stale: EditorialNoteStaleness) -> some View {
        let state: PrintState = if stale.isStale {
            .attention("Cut changed")
        } else {
            switch note.decision {
            case .pending:
                if note.hasProposedRepair {
                    .attention("Proposed repair")
                } else {
                    .other("Proposed")
                }
            case .accepted:
                .final
            case .revised:
                .edited
            case .dismissed:
                .excluded
            }
        }
        return PrintStateChip(state: state)
    }
}
