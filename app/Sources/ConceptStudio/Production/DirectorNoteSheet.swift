import AVFoundation
import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct DirectorNoteSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit
    let cut: SceneCut
    let placementID: UUID
    let endpoint: @MainActor () async throws -> ResolvedEndpoint
    @Environment(\.dismiss) private var dismiss
    @State private var context: DirectorNote?
    @State private var previousSceneID: SceneID?
    @State private var note = ""
    @State private var first = 0
    @State private var last = 0
    @State private var proposal = DirectorNote.Proposal()
    @State private var reviewing: DirectorNote.Action?
    @State private var queued = Set<UUID>()
    @State private var repairs: [TakeRecord] = []
    /// Repairs used from this note, newest last. Each is undone to the one before it.
    @State private var choices: [DirectorRepairChoice] = []
    @State private var operation = TakeRepair.Operation.region
    @State private var clock = TakeReviewClock()
    @State private var planning = false
    @State private var applied = false
    @State private var problem: String?

    private var actions: [DirectorNote.Action] {
        proposal.actions
    }

    private var asked: Bool {
        !actions.isEmpty || !proposal.unsupported.isEmpty
    }

    private var marked: Range<Int> {
        first ..< (last + 1)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Director’s note").font(.title2.bold())
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction).disabled(planning)
            }
            Divider()
            HStack(alignment: .top, spacing: 18) {
                VStack(alignment: .leading, spacing: 10) {
                    Picker("Continuity", selection: $previousSceneID) {
                        Text("Previous placement").tag(nil as SceneID?)
                        ForEach(project.scenes.filter { $0.id != scene.id }, id: \.id) {
                            Text($0.name + " · last choice").tag(Optional($0.id))
                        }
                    }.disabled(applied || planning)
                    if let context {
                        inputs(context)
                    } else if problem == nil { ProgressView("Reading the edit…") }
                }.frame(width: 335)
                Divider()
                if let context {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            results(context)
                            if !proposal.unsupported.isEmpty { unsupported }
                            if actions.contains(where: { $0.kind == .pause }) {
                                timing(context)
                                Divider()
                            }
                            ForEach(actions.filter { $0.kind != .pause }) { action in
                                repair(action, context: context)
                            }
                            if !asked {
                                Text("Review changes separately").font(.headline)
                                Text("Preview a longer pause here on your Mac. A hand or coat repair makes a new " +
                                    "take only after a separate price and mask review.")
                                Button("Preview half a second locally") {
                                    proposal = .init(actions: [
                                        .init(kind: .pause, change: "Give the answer half a second.", box: []),
                                    ])
                                }.disabled(planning)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
                    }
                }
            }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        }
        .padding(20).frame(width: 960, height: 690)
        .interactiveDismissDisabled(planning)
        .task(id: previousSceneID) { await load() }
        .onChange(of: session.compute.jobs.records) { refreshRepairs() }
        .onDisappear { clock.pause() }
        .sheet(item: $reviewing) { action in
            if let context, context.current.take.request.renderModel != .ltx25 {
                TakeRepairSheet(
                    session: session, project: project, sceneID: scene.id, parent: context.current.take,
                    frames: marked, retry: nil, operation: $operation, attempts: context.attempts,
                    queued: { _ in queued.insert(action.id) },
                    openCompute: { dismiss(); session.workspace = .compute },
                    checkSource: { try context.requireCurrent(marked, in: project) },
                    next: applied ? nil : actions.first { $0.kind == .pause }?.change,
                    change: action.change, region: action.region(in: context.current.media)
                )
            }
        }
    }

    @ViewBuilder private func results(_ context: DirectorNote) -> some View {
        if let chosen {
            Text("The repair is in the cut").font(.headline)
            Text("Anything below was worked out again from the repaired take. Repairs of the earlier take no longer "
                + "apply.").font(.caption)
            if applied {
                Text("Undo the pause before going back to the earlier take.").font(.caption)
            } else {
                Button("Go back to the earlier take") { restoreOriginal(chosen) }.disabled(planning)
            }
            Divider()
        } else if !asked, let next = context.current.take.repair?.next {
            Text("The note behind this repair also asked").font(.headline)
            Text(next).font(.callout)
        }
        ForEach(repairs) { repair in
            DirectorRepairReview(
                project: project, note: context, repair: repair, pauseApplied: applied, working: planning
            ) { use(repair, in: context) }
        }
    }

    @ViewBuilder private func inputs(_ context: DirectorNote) -> some View {
        HStack(alignment: .top) {
            frame(context.current, at: first)
            if let reference = context.previous {
                frame(reference, at: reference.frames.upperBound - 1)
            }
        }
        if context.previous == nil {
            Text(context.previousIssue ?? "No earlier chosen frame. Select a scene to match a coat.").font(.caption)
        }
        let source = context.current
        Group {
            Stepper("Repair from frame \(first)", value: $first, in: source.frames.lowerBound ... last)
            Stepper("Through frame \(last)", value: $last, in: first ... (source.frames.upperBound - 1))
        }.monospacedDigit().disabled(planning || asked)
        Text("What should change?").font(.headline)
        ShotWritingEditor(title: "Director’s instructions", text: $note, readOnly: planning || asked)
            .field(height: 85)
        Text("The shot prompt model receives these frames, their prompts, wardrobe and trim details, " +
            "and your note. Provider charges may apply. Asking starts no render.")
            .font(.caption).foregroundStyle(.secondary)
        if planning {
            ProgressView("Reading the note…").controlSize(.small)
        } else if !asked {
            Button("Propose changes") { ask(context) }
                .buttonStyle(.borderedProminent)
                .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else if !applied {
            Button("Revise note or marks") { clock.pause(); proposal = .init(); problem = nil }
        }
    }

    private func frame(_ source: DirectorNote.Source, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PhotoView(
                url: source.url,
                time: CMTime(seconds: source.media.presentationTimes[index], preferredTimescale: 600)
            )
            .frame(maxWidth: .infinity).frame(height: 140).background(.black)
            Text(source.title).font(.caption.bold()).lineLimit(2).help(source.title)
            Text("Frame \(index)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func timing(_ context: DirectorNote) -> some View {
        Text("A beat before the answer").font(.headline)
        if let pause = context.pause {
            Text("+\(DirectorPause.frames) frames at \(FrameGrid.fps) fps · $0 on this Mac")
                .font(.callout.bold())
            Text(pause.changes.joined(separator: "\n")).font(.callout.monospacedDigit())
            Text("The chosen takes stay intact.").font(.caption)
            RevisionScopeView(scope: .pause, keep: proposal.keep)
            if clock.reels.count == 2 {
                HStack {
                    ForEach(Array(clock.reels.enumerated()), id: \.element.id) { index, reel in
                        VStack(spacing: 5) {
                            TakeReviewPicture(player: reel.player).frame(height: 176).background(.black)
                            Button(index == 0 ? "Hear original" : "Hear pause") {
                                clock.listen(to: .init(reel: reel.id, index: nil))
                            }
                            .disabled(reel.audioTracks == 0)
                            .accessibilityValue(clock.audible?.reel == reel.id ? "Playing audio" : "Muted")
                        }
                    }
                }
                HStack {
                    Button(clock.playing ? "Pause both" : "Play both") { clock.toggle() }
                    Button("Back to cut") { clock.scrub(to: max(0, pause.atFrame - FrameGrid.fps)) }
                    Spacer()
                    Text("Frame \(clock.frame)").font(.caption.monospacedDigit())
                }
                Slider(
                    value: Binding(get: { Double(clock.frame) }, set: { clock.scrub(to: Int($0)) }),
                    in: 0 ... Double(clock.frameCount - 1),
                    step: 1
                )
                .accessibilityLabel("Compare cuts")
                Button(applied ? "Undo pause" : "Apply pause only") { commit(pause) }
                    .buttonStyle(.borderedProminent)
            } else { ProgressView("Preparing the comparison…") }
        } else {
            Text("There aren’t twelve unused frames on the 24 fps sources at this cut. Check the trims, " +
                "overlapping placements and active finishes, or choose another performance.")
        }
    }

    private var unsupported: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Not possible from a note").font(.headline)
            ForEach(Array(proposal.unsupported.enumerated()), id: \.offset) { Text("• " + $0.element) }
            Text("Nothing here will do this. Take review can redraw marked frames or replace a line.")
                .font(.caption)
            Divider()
        }
    }

    private func repair(_ action: DirectorNote.Action, context: DirectorNote) -> some View {
        let hand = action.kind == .hand
        let source = context.current
        let issue = TakeRepair.regionIssue(source.take, frames: marked)
        return VStack(alignment: .leading, spacing: 6) {
            Text(hand ? "Hand repair" : "Coat continuity").font(.headline)
            Text(action.change).font(.callout).textSelection(.enabled)
            if let issue {
                Text(issue).font(.callout)
            } else {
                Text("Makes a new take from frames \(first)–\(last) of \(source.title). The cut keeps this one until "
                    + "you choose the new take.").font(.caption)
                area(action, source: source)
                if !hand {
                    Text("The mask and corrected text guide the repair. The earlier picture stays out of the render.")
                        .font(.caption)
                }
                RevisionScopeView(
                    scope: .repair(.region, frames: marked, media: source.media), keep: proposal.keep
                )
                Text(TakeRepair.priceBasis(
                    attempts: context.attempts, parent: source.take, operation: .region, frames: marked,
                    quote: ProductionOperationQuote(rental: session.compute.rental)
                )).font(.caption)
                if queued.contains(action.id) {
                    Text("Queued separately in Compute").font(.callout.bold())
                } else if !hand, context.previous == nil {
                    Text("Choose a continuity reference before restoring the coat.").font(.callout)
                } else {
                    Button(hand ? "Review hand and price…" : "Review coat and price…") { review(action, in: context) }
                }
            }
            Divider()
        }
    }

    @ViewBuilder private func area(_ action: DirectorNote.Action, source: DirectorNote.Source) -> some View {
        if let region = action.region(in: source.media) {
            PhotoView(url: source.url, time: TakeReviewTiming.shotTime(first))
                .frame(maxWidth: .infinity).frame(height: 150).background(.black)
                .overlay { RepairRegionOutline(region: region) }
            Text("Suggested area \(region.x), \(region.y) · \(region.width) × \(region.height) px. "
                + "A model placed it, so check it in the review.")
                .font(.caption.monospacedDigit())
        } else {
            Text(action.box.isEmpty ? "Draw the affected area in the review."
                : "The suggested area is not inside this picture. Draw it in the review.").font(.caption)
        }
    }

    private func review(_ action: DirectorNote.Action, in context: DirectorNote) {
        clock.pause()
        do {
            try context.requireCurrent(marked, in: project)
            problem = nil
            operation = .region
            reviewing = action
        } catch { problem = StudioSession.describe(error) }
    }

    private var history: SceneEditHistory {
        session.editHistory(for: scene.id)
    }

    private var chosen: DirectorRepairChoice? {
        choices.last
    }

    private func load() async {
        clock.configure([], plannedFrames: 1)
        context = nil
        proposal = .init()
        problem = nil
        do {
            let loaded = try await DirectorNote.load(
                project: project, scene: scene, edit: chosen?.edit ?? edit, cut: chosen?.cut ?? cut,
                placementID: placementID,
                previousSceneID: previousSceneID ?? scene.id
            )
            try Task.checkCancellation()
            first = loaded.current.frames.lowerBound
            last = loaded.current.frames.upperBound - 1
            context = loaded
            refreshRepairs()
            if let pause = loaded.pause { try await pause.compare(with: chosen?.cut ?? cut, clock: clock) }
        } catch {
            if !Task.isCancelled { problem = StudioSession.describe(error) }
        }
    }

    private func refreshRepairs() {
        guard let context else { return }
        do { repairs = try context.repairs(in: project) } catch { problem = StudioSession.describe(error) }
    }

    /// Everything the note worked out belonged to the old movie. Only the director’s waiting pause carries over.
    private func use(_ repair: TakeRecord, in source: DirectorNote) {
        clock.pause()
        planning = true
        Task { @MainActor in
            defer { planning = false }
            do {
                let choice = try await source.choose(repair.id, scene: scene, cut: cut, in: project)
                choices.append(choice)
                history.record("repair choice", from: choice.original, to: choice.edit)
                await load()
                if context != nil, let next = repair.repair?.next {
                    proposal = .init(actions: [.init(kind: .pause, change: next, box: [])])
                }
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func restoreOriginal(_ choice: DirectorRepairChoice) {
        clock.pause()
        do {
            try choice.undo(in: project)
            choices.removeLast()
            history.reconcile(with: choice.original)
            Task { await load() }
        } catch { problem = StudioSession.describe(error) }
    }

    private func ask(_ source: DirectorNote) {
        planning = true
        problem = nil
        Task { @MainActor in
            defer { planning = false }
            do {
                proposal = try await source.propose(note, frames: marked, using: endpoint())
                if !asked {
                    problem = "Ask for a hand repair, the earlier coat or a half-second pause."
                }
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func commit(_ pause: DirectorPause) {
        clock.pause()
        do {
            if applied {
                try pause.undo(in: project)
                history.reconcile(with: pause.original)
            } else {
                try pause.apply(in: project)
                history.record("pause", from: pause.original, to: pause.proposed)
            }
            applied.toggle()
            problem = nil
        } catch { problem = StudioSession.describe(error) }
    }
}
