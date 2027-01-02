import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// The part of the note an action answers, in the director's words.
struct NoteWords: View {
    let answer: DirectorNote.Answer

    var body: some View {
        if !answer.words.isEmpty {
            Text("You wrote: " + answer.words.map { "“\($0)”" }.joined(separator: ", "))
                .font(.caption).foregroundStyle(.secondary).textSelection(.enabled)
        }
    }
}

/// A free change to the cut, compared with the cut before it.
struct DirectorCutChangeCard: View {
    let desk: DirectorCutDesk
    let answer: DirectorNote.Answer
    let kind: DirectorCutChange.Kind
    let keep: Set<RevisionScope.Part>
    let report: (any Error) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(kind.title).font(.headline)
            NoteWords(answer: answer)
            if let change = desk.change(kind) {
                Text("$0 on this Mac").font(.callout.bold())
                Text(change.changes.joined(separator: "\n")).font(.callout.monospacedDigit())
                RevisionScopeView(scope: scope, keep: keep)
                if desk.shown == kind {
                    comparison(change)
                } else {
                    Button("Compare this change") { run { try await desk.show(kind) } }
                }
                Button(desk.isApplied(kind) ? kind.undoTitle : kind.applyTitle) {
                    run { if desk.isApplied(kind) { try await desk.undo(kind) } else { try await desk.apply(kind) } }
                }
                .buttonStyle(.borderedProminent)
                .disabled(desk.working || (desk.isApplied(kind) && !desk.canUndo(kind)))
                if desk.isApplied(kind), !desk.canUndo(kind) {
                    Text("Undo the newer change first.").font(.caption)
                }
            } else if desk.working {
                ProgressView("Preparing the comparison…")
            } else {
                Text(kind.refusal).fixedSize(horizontal: false, vertical: true)
            }
            Divider()
        }
    }

    private var scope: RevisionScope {
        switch kind {
        case .pause: .pause
        case let .trim(frames): .trim(
                playing: frames.count,
                now: desk.change(kind)?.before.placements.first { $0.id == desk.placementID }
                    .map { $0.outFrameExclusive - $0.inFrame } ?? frames.count
            )
        case .crop: .crop
        }
    }

    @ViewBuilder private func comparison(_ change: DirectorCutChange) -> some View {
        let clock = desk.clock
        if clock.reels.count == 2 {
            HStack {
                ForEach(Array(clock.reels.enumerated()), id: \.element.id) { index, reel in
                    VStack(spacing: 5) {
                        TakeReviewPicture(player: reel.player).frame(height: 176).background(.black)
                        Button(index == 0 ? "Hear original" : "Hear change") {
                            clock.listen(to: .init(reel: reel.id, index: nil))
                        }
                        .disabled(reel.audioTracks == 0)
                        .accessibilityValue(clock.audible?.reel == reel.id ? "Playing audio" : "Muted")
                    }
                }
            }
            HStack {
                Button(clock.playing ? "Pause both" : "Play both") { clock.toggle() }
                Button("Back to cut") { clock.scrub(to: change.start) }
                Spacer()
                Text("Frame \(clock.frame)").font(.caption.monospacedDigit())
            }
            Slider(
                value: Binding(get: { Double(clock.frame) }, set: { clock.scrub(to: Int($0)) }),
                in: 0 ... Double(max(1, clock.frameCount - 1)),
                step: 1
            )
            .accessibilityLabel("Compare cuts")
        } else { ProgressView("Preparing the comparison…") }
    }

    private func run(_ work: @escaping @MainActor () async throws -> Void) {
        Task { @MainActor in
            do { try await work() } catch { report(error) }
        }
    }
}

private extension DirectorCutChange.Kind {
    var title: String {
        switch self {
        case .pause: "A beat before the answer"
        case .trim: "Trim the shot"
        case .crop: "Frame it tighter"
        }
    }

    var applyTitle: String {
        switch self {
        case .pause: "Apply pause only"
        case .trim: "Apply trim only"
        case .crop: "Apply framing only"
        }
    }

    var undoTitle: String {
        switch self {
        case .pause: "Undo pause"
        case .trim: "Undo trim"
        case .crop: "Undo framing"
        }
    }

    /// Why this cut can't have it.
    var refusal: String {
        switch self {
        case .pause: "There aren’t twelve unused frames on the 24 fps sources at this cut. Check the trims, "
            + "overlapping placements and active finishes, or choose another performance."
        case .trim: "The cut already plays these frames, or a finish was made for the trim it has. Trim the shot "
            + "under Edit."
        case .crop: "The cut already has this framing."
        }
    }
}

/// A paid repair of this take. Its price is on the next sheet, before anything is sent.
struct DirectorRepairCard: View {
    let answer: DirectorNote.Answer
    let operation: TakeRepair.Operation
    let note: DirectorNote
    /// The marked frames the cut still plays.
    let frames: Range<Int>
    let keep: Set<RevisionScope.Part>
    let queued: Bool
    let review: () -> Void

    var body: some View {
        let source = note.current
        VStack(alignment: .leading, spacing: 6) {
            Text(operation.rawValue).font(.headline)
            NoteWords(answer: answer)
            Text(answer.change).font(.callout).textSelection(.enabled)
            if frames.isEmpty {
                Text("The cut no longer plays the frames you marked. Undo the trim to repair them.").font(.callout)
            } else if let issue = TakeRepair.issue(operation, of: source.take, frames: frames) {
                Text(issue).font(.callout)
            } else {
                Text("Makes a new take from frames \(frames.lowerBound)–\(frames.upperBound - 1) of \(source.title). "
                    + "The cut keeps this one until you choose the new take.").font(.caption)
                if operation.needsBox { area(source) }
                if operation.needsRecording {
                    Text("You choose the recording of the line in the review.").font(.caption)
                }
                if answer.matchesEarlierScene {
                    Text("The mask and corrected text guide the repair. The earlier picture stays out of the render.")
                        .font(.caption)
                }
                RevisionScopeView(scope: .repair(operation, frames: frames, media: source.media), keep: keep)
                Text(TakeRepair.priceBasis).font(.caption)
                if queued {
                    Text("Queued separately in Compute").font(.callout.bold())
                } else if answer.matchesEarlierScene, note.previous == nil {
                    Text("Choose a continuity reference before matching clothes to it.").font(.callout)
                } else {
                    Button("Review repair and price…") { review() }
                }
            }
            Divider()
        }
    }

    @ViewBuilder private func area(_ source: DirectorNote.Source) -> some View {
        if let region = answer.region(in: source.media) {
            PhotoView(url: source.url, time: source.media.time(ofSourceFrame: frames.lowerBound))
                .frame(maxWidth: .infinity).frame(height: 150).background(.black)
                .overlay { RepairRegionOutline(region: region) }
            Text("Suggested area \(region.x), \(region.y) · \(region.width) × \(region.height) px. "
                + "A model placed it, so check it in the review.")
                .font(.caption.monospacedDigit())
        } else {
            Text(answer.box.isEmpty ? "Draw the affected area in the review."
                : "The suggested area is not inside this picture. Draw it in the review.").font(.caption)
        }
    }
}

/// Drafted text for another take. Saving it renders nothing.
struct DirectorNewTakeCard: View {
    let answer: DirectorNote.Answer
    let text: FilmPart.Text
    let fixedSeed: Int?
    let keep: Set<RevisionScope.Part>
    let working: Bool
    let use: () -> Void

    private var same: Bool {
        answer.change == text.text
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("A new take").font(.headline)
            NoteWords(answer: answer)
            Text(same ? "The shot’s text stays as it is. Another take gives another performance."
                : "No repair does this, so the shot needs another take with this text:")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
            if !same {
                Text(answer.change).font(.callout).textSelection(.enabled)
                    .padding(8).frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
                DisclosureGroup("The text now") {
                    Text(text.text.isBlank ? "Empty" : text.text).font(.callout).textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }.font(.caption)
            }
            if same, let fixedSeed {
                Text("The shot has the fixed seed \(String(fixedSeed)), so it would give the same take again. Clear "
                    + "the seed on the shot page first.").font(.callout)
            }
            RevisionScopeView(scope: .newTake, keep: keep)
            Button(same ? "Open the shot…" : "Save this text and open the shot…") { use() }.disabled(working)
            Text("Nothing is rendered yet. The shot page shows the price before you render, and the cut keeps this "
                + "take until you choose another.").font(.caption)
            Divider()
        }
    }
}
