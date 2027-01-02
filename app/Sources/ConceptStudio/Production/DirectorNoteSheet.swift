import AVFoundation
import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

/// Any remark about a take in the cut, and the ways Studio can act on it. Each one is confirmed on its own.
struct DirectorNoteSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit
    let cut: SceneCut
    let placementID: UUID
    var transport: any HTTPStreamingTransport = URLSessionTransport()
    @Environment(\.dismiss) private var dismiss
    @State private var context: DirectorNote?
    @State private var previousSceneID: SceneID?
    @State private var note = ""
    @State private var first = 0
    @State private var last = 0
    @State private var proposal = DirectorNote.Proposal()
    /// The pause a used repair left waiting. It stays on offer while the rest of the note is asked about.
    @State private var carried: DirectorNote.Answer?
    /// What the model could not be told about the film.
    @State private var leftOut: [String] = []
    @State private var desk: DirectorCutDesk?
    @State private var reviewing: DirectorNote.Answer?
    @State private var queued = Set<UUID>()
    @State private var repairs: [TakeRecord] = []
    /// Repairs used from this note, newest last. Each is undone to the one before it.
    @State private var choices: [DirectorRepairChoice] = []
    @State private var operation = TakeRepair.Operation.region
    @State private var planning = false
    @State private var problem: String?

    private var asked: Bool {
        proposal.answers.contains { $0.id != carried?.id }
    }

    private var applied: Bool {
        desk?.applied.isEmpty == false
    }

    private var repairAnswers: [DirectorNote.Answer] {
        proposal.answers.filter { $0.route.repair != nil }
    }

    /// The marked frames the cut still plays. A trim from the same note can take some of them away.
    private var marked: Range<Int> {
        let frames = first ..< (last + 1)
        return desk?.plays.map(frames.clamped) ?? frames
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
                            if !proposal.answers.isEmpty { answers(context) } else {
                                Text("Review changes separately").font(.headline)
                                Text("Trims, framing and pauses are previewed here on your Mac. A repair or a new "
                                    + "take is made only after you see its price.")
                                Button("Preview half a second locally") { offer(.init(answers: [.pause])) }
                                    .disabled(planning)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(3)
                    }
                }
            }
            if let problem { FailureNotice(problem) }
        }
        .padding(20).frame(width: 960, height: 690)
        .interactiveDismissDisabled(planning)
        .task(id: previousSceneID) { await load() }
        .onChange(of: session.compute.jobs.records) { refreshRepairs() }
        .onDisappear { desk?.clock.pause() }
        .sheet(item: $reviewing) { answer in
            if let context {
                TakeRepairSheet(
                    session: session, project: project, sceneID: scene.id, parent: context.current.take,
                    frames: marked, retry: nil, operation: $operation, attempts: context.attempts,
                    queued: { _ in queued.insert(answer.id) },
                    checkSource: { try context.requireCurrent(marked, in: project) },
                    next: waiting.first { $0.route == .pause }?.change, later: later(after: answer),
                    change: answer.change, region: answer.region(in: context.current.media)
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
                Text("Undo the changes to the cut before going back to the earlier take.").font(.caption)
            } else {
                Button("Go back to the earlier take") { restoreOriginal(chosen) }.disabled(planning)
            }
            Divider()
        } else if !asked, let next = context.current.take.repair?.next {
            Text("The note behind this repair also asked").font(.headline)
            Text(next).font(.callout)
        }
        if !asked, let later = context.current.take.repair?.later, note == later {
            Text("The rest of that note is in the box on the left. Propose changes to go on with it.").font(.callout)
        }
        ForEach(repairs) { repair in
            DirectorRepairReview(
                project: project, note: context, repair: repair, cutChanged: applied, working: planning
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
            Text(context.previousIssue ?? "No earlier chosen frame. Select a scene to match clothes.").font(.caption)
        }
        let source = context.current
        Group {
            Stepper("Repair from frame \(first)", value: $first, in: source.frames.lowerBound ... last)
            Stepper("Through frame \(last)", value: $last, in: first ... (source.frames.upperBound - 1))
        }.monospacedDigit().disabled(planning || asked)
        Text("What should change?").font(.headline)
        Text("Write any remark about this take. Studio finds the smallest way to do each part of it: a trim, a "
            + "pause, a framing, a repair or a new take.")
            .font(.callout).fixedSize(horizontal: false, vertical: true)
        ShotWritingEditor(title: "Director’s instructions", text: $note, readOnly: planning || asked)
            .field(height: 85)
        Text("The model you chose for “\(ModelJob.directorNote.title)” receives your note, frames of this take, the "
            + "shot’s text and trims, the shots beside it, the wardrobe, the linked script and why earlier takes "
            + "were rejected. Provider charges may apply. Asking starts no render.")
            .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        ForEach(session.mediaNotes(for: .directorNote), id: \.self) { Text($0).font(.caption) }
        if planning {
            ProgressView("Reading the note…").controlSize(.small)
        } else if !asked {
            Button("Propose changes") { ask(context) }
                .buttonStyle(.borderedProminent)
                .disabled(note.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
        } else if !applied {
            Button("Revise note or marks") { problem = nil; offer(.init()) }
        }
    }

    private func frame(_ source: DirectorNote.Source, at index: Int) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            PhotoView(url: source.url, time: source.media.time(ofSourceFrame: index))
                .frame(maxWidth: .infinity).frame(height: 140).background(.black)
            Text(source.title).font(.caption.bold()).lineLimit(2).help(source.title)
            Text("Frame \(index)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func answers(_ context: DirectorNote) -> some View {
        let refused = proposal.answers.filter { $0.route == .none }
        let missed = asked ? proposal.unanswered(in: note) : []
        if !leftOut.isEmpty {
            Text("The model did not get everything. " + leftOut.joined(separator: " "))
                .font(.caption).fixedSize(horizontal: false, vertical: true)
        }
        if !refused.isEmpty || !missed.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                if !refused.isEmpty { Text("Not possible from a note").font(.headline) }
                ForEach(refused) { answer in
                    NoteWords(answer: answer)
                    Text(answer.change).font(.callout).fixedSize(horizontal: false, vertical: true)
                }
                if !missed.isEmpty {
                    Text("The model said nothing about").font(.headline)
                    ForEach(missed, id: \.self) { Text("• " + $0) }
                    Text("Ask about this on its own if you want it changed.").font(.caption)
                }
                Divider()
            }
        }
        if proposal.answers.allSatisfy({ $0.route == .nothing }), missed.isEmpty {
            Text("This note doesn’t ask for a change.")
        }
        if let desk {
            ForEach(proposal.answers) { answer in
                if let kind = answer.cutChange {
                    DirectorCutChangeCard(desk: desk, answer: answer, kind: kind, keep: proposal.keep) {
                        problem = StudioSession.describe($0)
                    }
                }
            }
        }
        if repairAnswers.count > 1 {
            Text("Each repair makes a take of its own from this one. Do one and use it. The note then goes on with "
                + "the rest.").font(.callout).fixedSize(horizontal: false, vertical: true)
        }
        ForEach(repairAnswers) { answer in
            if let operation = answer.route.repair {
                DirectorRepairCard(
                    answer: answer, operation: operation, note: context, frames: marked, keep: proposal.keep,
                    queued: queued.contains(answer.id)
                ) { review(answer, as: operation, in: context) }
            }
        }
        ForEach(proposal.answers.filter { $0.route == .newTake }) { answer in
            DirectorNewTakeCard(
                answer: answer, text: context.shotText, fixedSeed: context.fixedSeed, keep: proposal.keep,
                working: planning
            ) { useText(answer.change, in: context) }
        }
    }

    private func words(_ answers: [DirectorNote.Answer]) -> [String] {
        answers.map { $0.words.joined(separator: ", ") }.filter { !$0.isBlank }
    }

    /// What the note asked for that isn't in the cut yet.
    private var waiting: [DirectorNote.Answer] {
        proposal.answers.filter { answer in
            ![.none, .nothing].contains(answer.route)
                && !(answer.cutChange.map { desk?.isApplied($0) == true } ?? false)
        }
    }

    /// The rest of the note, to ask about again when this repair is in the cut. The pause goes with the repair itself.
    private func later(after answer: DirectorNote.Answer) -> String? {
        let rest = words(waiting.filter { $0.id != answer.id && $0.route != .pause })
        return rest.isEmpty ? nil : rest.joined(separator: "\n")
    }

    /// Saves the drafted text as one step of Undo and goes to the shot. Rendering is a click there.
    private func useText(_ text: String, in context: DirectorNote) {
        desk?.clock.pause()
        let shot = context.current.take.shotID
        do {
            try project.change(
                .shotText(scene.id, shot), to: text, basedOn: context.shotText.version, by: .person,
                named: "Change shot text from note"
            )
            dismiss()
            session.openScene(scene.id, shotID: shot)
        } catch { problem = StudioSession.describe(error) }
    }

    private func review(
        _ answer: DirectorNote.Answer, as repair: TakeRepair.Operation, in context: DirectorNote
    ) {
        desk?.clock.pause()
        do {
            try context.requireCurrent(marked, in: project)
            problem = nil
            operation = repair
            reviewing = answer
        } catch { problem = StudioSession.describe(error) }
    }

    private var chosen: DirectorRepairChoice? {
        choices.last
    }

    private func load() async {
        desk?.clock.pause()
        desk = nil
        context = nil
        proposal = .init()
        leftOut = []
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
            desk = DirectorCutDesk(
                project: project, scene: scene, placementID: placementID, edit: chosen?.edit ?? edit,
                cut: chosen?.cut ?? cut
            )
            if note.isBlank, let later = loaded.current.take.repair?.later { note = later }
            refreshRepairs()
            if carried != nil { try await show(.init()) }
        } catch {
            if !Task.isCancelled { problem = StudioSession.describe(error) }
        }
    }

    private func refreshRepairs() {
        guard let context else { return }
        do { repairs = try context.repairs(in: project) } catch { problem = StudioSession.describe(error) }
    }

    /// Everything the note worked out belonged to the old movie. The director’s waiting pause carries over, and so do
    /// the words nothing has been done about.
    private func use(_ repair: TakeRecord, in source: DirectorNote) {
        desk?.clock.pause()
        planning = true
        // A change that was taken off so the repair could go in is still wanted.
        let free = waiting.filter { $0.cutChange != nil }
        let rest = (repair.repair?.later?.components(separatedBy: "\n") ?? [])
        let later = rest + words(free.filter { $0.route != .pause }).filter { !rest.contains($0) }
        let pause = repair.repair?.next ?? free.first { $0.route == .pause }?.change
        Task { @MainActor in
            defer { planning = false }
            do {
                let choice = try await source.choose(repair.id, scene: scene, cut: cut, in: project)
                choices.append(choice)
                note = later.joined(separator: "\n")
                carried = pause.map { .init(words: [], route: .pause, change: $0) }
                await load()
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func restoreOriginal(_ choice: DirectorRepairChoice) {
        desk?.clock.pause()
        do {
            try choice.undo(in: project)
            choices.removeLast()
            carried = nil
            Task { await load() }
        } catch { problem = StudioSession.describe(error) }
    }

    private func ask(_ source: DirectorNote) {
        planning = true
        problem = nil
        Task { @MainActor in
            defer { planning = false }
            do {
                let facts = try await source.facts(from: FilmFacts(project: project, openScene: scene), for: session)
                leftOut = facts.leftOut.map(\.sentence)
                try await show(source.propose(
                    note, frames: marked, knowing: facts, using: session, film: project, transport: transport
                ))
            } catch { problem = StudioSession.describePromptError(error) }
        }
    }

    private func offer(_ proposal: DirectorNote.Proposal) {
        desk?.clock.pause()
        leftOut = []
        Task { @MainActor in
            do { try await show(proposal) } catch { problem = StudioSession.describe(error) }
        }
    }

    private func show(_ proposal: DirectorNote.Proposal) async throws {
        var proposal = proposal
        if let carried, !proposal.answers.contains(where: { $0.route == .pause }) { proposal.answers.append(carried) }
        self.proposal = proposal
        try await desk?.offer(proposal.answers.compactMap(\.cutChange))
    }
}
