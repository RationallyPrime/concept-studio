import ConceptCore
import PrevisCore
import SwiftUI

struct ShotRevealSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let edit: SceneEdit
    let plan: ShotPlan
    let endpoint: @MainActor () async throws -> ResolvedEndpoint

    @Environment(\.dismiss) private var dismiss
    @State private var actors: [PrevisEntity] = []
    @State private var actorID = ""
    @State private var question = ""
    @State private var reply: ShotRevealQuestion.Reply?
    @State private var rehearsal: ShotReveal?
    @State private var selected = Set<Int>()
    @State private var frame = 0
    @State private var history: [TakeRecord] = []
    @State private var busy: String?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                Text("Direct a reveal").font(.title2.bold())
                Text("\(scene.name) · \(shot.name)").foregroundStyle(.secondary)
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            Divider()
            HStack {
                TextField("Ask about this shot", text: $question)
                Button("Ask") { ask() }
                    .disabled(question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || session.demoMode)
            }
            Text(
                "Ask sends shot text, cast, camera, edit and rehearsal notes to your prompt model. " +
                    "Provider charges may apply. Answers cannot change the project or start a render."
            )
            .font(.caption).foregroundStyle(.secondary)
            if let reply {
                HStack {
                    ScrollView {
                        Text(reply.answer).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(maxHeight: 60)
                    if let actor = actors.first(where: { $0.id == reply.actorID }) {
                        Button("Rehearse four for \(actor.name)") {
                            actorID = actor.id
                            rehearse()
                        }
                    }
                }
            }
            HStack {
                Picker("Discover", selection: Binding(get: { actorID }, set: { actorID = $0; reset() })) {
                    ForEach(actors) { Text($0.name).tag($0.id) }
                }.frame(maxWidth: 272)
                Button("Rehearse four reveals") { rehearse() }.disabled(actorID.isEmpty)
                Text("$0 · On this Mac").foregroundStyle(.secondary)
            }
            if let rehearsal {
                comparison(rehearsal)
                approval(rehearsal)
            } else {
                Text(
                    actors.isEmpty ? "Add an actor in Blockout to rehearse an entrance." :
                        "Choose someone who enters the shot. Compare the original with four changes to the timing."
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if let busy { ProgressView(busy).controlSize(.small) }
            if let problem { Text(problem).foregroundStyle(.red).textSelection(.enabled) }
        }
        .disabled(busy != nil)
        .interactiveDismissDisabled(busy != nil)
        .padding(20).frame(width: 1040, height: 700)
        .onAppear {
            do {
                let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: store.catalog)
                let people = StagingAnalysis.characters(in: evaluator.frame(0)).filter(\.isPerson).map(\.entityID)
                actors = scene.entities.filter { people.contains($0.id) }
                actorID = actors.first?.id ?? ""
                history = try project.takes(sceneID: scene.id, shotID: shot.id)
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func comparison(_ proposal: ShotReveal) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ForEach([proposal.original] + proposal.alternatives) { setup in
                    VStack(alignment: .leading, spacing: 6) {
                        RevealPicture(setup: setup, frame: frame, store: store)
                        Button("First visible · \(setup.frame)") { frame = setup.frame }
                        Text(setup.change).font(.caption).lineLimit(2).fixedSize(horizontal: false, vertical: true)
                        if setup.id != proposal.original.id {
                            Toggle("Choose \(setup.frame)", isOn: choice(setup.frame))
                                .toggleStyle(.checkbox)
                                .disabled(selected.count == 2 && !selected.contains(setup.frame))
                        }
                    }.frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            HStack {
                Text("Frame \(frame)").monospacedDigit()
                Slider(
                    value: Binding(get: { Double(frame) }, set: { frame = Int($0) }),
                    in: 0 ... Double(shot.frameCount - 1),
                    step: 1
                )
                .accessibilityLabel("Scrub all five setups")
            }
            Text(
                "First visible means the first frame that shows any of this actor’s pose guide. " +
                    "The generated performance can differ. Both takes follow their own pose guide with seed " +
                    "\(proposal.seed), the same cast, text and duration. The original blocking and cut stay intact."
            )
            .foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder private func approval(_ proposal: ShotReveal) -> some View {
        Divider()
        if session.demoMode || store.isReadOnly {
            Text("Read-only rehearsal")
        } else if !plan.hasShotText(for: shot) {
            Text("Write the shot on Setup before approving new takes.")
        } else if let quote = ProductionOperationQuote(rental: session.compute.rental) {
            let estimate = ShotRenderEstimate.current(
                takes: history, plan: proposal.renderPlan, shot: shot, scene: scene, project: project,
                rental: session.compute.rental
            )
            Text(quote.description(estimate: estimate, forTakes: true)).font(.callout)
            if session.shotPromptWriter(for: plan.recipe(for: shot)) != nil {
                Text("The prompt model will write once for both takes. Provider charges may apply.").font(.caption)
            }
            HStack {
                Text("\(selected.count) of 2 chosen")
                Spacer()
                Button("Approve and queue two takes") { approve(proposal, quote: quote, estimate: estimate) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.count != 2 || session.editing)
            }
        } else {
            Text("Review a render pod and its price in Compute before approving two takes.")
        }
    }

    private func reset() {
        selected.removeAll()
        reply = nil
        rehearsal = nil
        problem = nil
    }

    private func choice(_ candidate: Int) -> Binding<Bool> {
        Binding(get: { selected.contains(candidate) }, set: { include in
            if !include { selected.remove(candidate) } else if selected.count < 2 { selected.insert(candidate) }
        })
    }

    private func rehearse() {
        reset()
        busy = "Checking the view from the camera…"
        Task { @MainActor in
            defer { busy = nil }
            do {
                let proposal = try await ShotReveal.rehearse(
                    scene: scene, shot: shot, actorID: actorID, catalog: store.catalog, edit: edit, plan: plan
                )
                rehearsal = proposal
                frame = proposal.original.frame
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func ask() {
        busy = "Reading the shot…"
        problem = nil
        reply = nil
        Task { @MainActor in
            defer { busy = nil }
            do {
                let context = ShotRevealQuestion(
                    project: project, scene: scene, shot: shot, edit: edit, plan: plan, rehearsal: rehearsal
                )
                reply = try await context.ask(question, using: endpoint())
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func approve(_ proposal: ShotReveal, quote: ProductionOperationQuote, estimate: ShotRenderEstimate?) {
        guard busy == nil, !session.editing, !store.isReadOnly, session.flushShots() else { return }
        problem = nil
        busy = "Preparing two takes…"
        Task { @MainActor in
            defer { busy = nil }
            do {
                try await proposal.queue(
                    selected: selected, session: session, project: project, catalog: store.catalog,
                    quote: quote, estimate: estimate
                )
                session.shotStep = .takes
                dismiss()
            } catch { problem = StudioSession.describe(error) }
        }
    }
}

private struct RevealPicture: View {
    let setup: ShotReveal.Setup
    let frame: Int
    let store: ShotsStore
    @State private var image: CGImage?

    var body: some View {
        Rectangle().fill(InstantPrint.frame).frame(height: 158)
            .overlay {
                if let image {
                    Image(decorative: image, scale: 1).resizable().scaledToFit()
                } else {
                    Text("Frame \(frame)").foregroundStyle(.white)
                }
            }
            .task(id: frame) {
                image = nil
                await StoryboardFrames.drawKeys(
                    setup.scene, shot: setup.shot, frames: [frame], catalog: store.catalog,
                    plateFolder: store.plateFolder
                ) { _, result in image = result }
            }
    }
}
