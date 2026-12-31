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
    @AppStorage("ConceptStudio.renderHubRepositories") private var renderRepos = ""
    @State private var review: ShotReveal.Review?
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
            Text("Ask sends shot text, cast, camera, edit and rehearsal notes to your prompt model. " +
                "Provider charges may apply. Answers cannot change the project or start a render.")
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
                Text(actors.isEmpty ? "Add an actor in Blockout to rehearse an entrance." :
                    "Choose someone who enters the shot. Compare the original with four changes to the timing.")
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
            Text("First visible means the first frame that shows any of this actor’s pose guide. " +
                "The generated performance can differ. Both takes follow their own pose guide with seed " +
                "\(proposal.seed), the same cast, text and duration. The original blocking and cut stay intact.")
                .foregroundStyle(.secondary).font(.callout)
        }
    }

    @ViewBuilder private func approval(_ proposal: ShotReveal) -> some View {
        Divider()
        if session.demoMode || store.isReadOnly {
            Text("Read-only rehearsal")
        } else if !plan.hasShotText(for: shot) {
            Text("Write the shot on Setup before approving new takes.")
        } else if let review, review.selected == selected,
                  review.price.account == session.gpu.runpodKeyFingerprint {
            priceReview(proposal, review: review)
        } else {
            HStack {
                Text("\(selected.count) of 2 chosen")
                Spacer()
                FilmSetupButton(session: session, route: .h3(proposal.renderPlan.h3Variant))
                Button("Review two takes on Serverless…") { prepare(proposal) }
                    .buttonStyle(.borderedProminent)
                    .disabled(selected.count != 2 || session.editing || session.busy)
            }
        }
    }

    private func priceReview(_ proposal: ShotReveal, review: ShotReveal.Review) -> some View {
        let pending = project.refPacksPendingPublication(for: proposal.renderPlan.routes)
        let files = pending.flatMap(\.files)
        let publication = files.isEmpty ? nil : session.huggingFace.username.map {
            RefPackPublishing.Review(owner: $0, files: files)
        }
        let operation = FilmSetup.Operation.take(
            publish: FilmSetup.needsPublisher(localPacks: !pending.isEmpty, repositories: renderRepos),
            long: proposal.plan.recipe(for: shot) == .longTake,
            privateInputs: !proposal.renderPlan.routes.isEmpty
        )
        let missing = session.filmSetup(for: review.route).outstanding(for: operation)
        let price = review.price
        let token = session.checkedRenderToken(
            for: review.route, privateInputs: !proposal.renderPlan.routes.isEmpty
        )
        let frames = selected.sorted().map(String.init).joined(separator: " and ")
        return VStack(alignment: .leading, spacing: 6) {
            Text("RunPod Serverless · \(review.route.title) · First visible at frames \(frames)")
                .font(.headline)
            Text("\(StudioMoney.perHour(price.hourlyRate)) for up to \(Int(price.seconds)) seconds per take. "
                + "Maximum execution charge \(StudioMoney.format(2 * price.maximumExecutionCost)) for both. "
                + ComputePresentation.serverlessExtras)
            Text("Both takes use the same words and seed. The second starts after the first movie is verified. "
                + (token?.isEmpty == false ? "RunPod stores your Hugging Face read token as a secret." : ""))
            if session.shotPromptWriter(for: proposal.plan.recipe(for: shot)) != nil {
                Text("The prompt model will write once for both takes. Provider charges may apply.")
            }
            if let publication {
                let names = pending.map(\.record.name).joined(separator: ", ")
                Text("Missing RefPacks (\(names)) upload to your private Hugging Face dataset "
                    + "\(publication.owner)/\(RefPackPublishing.repoName). " + RefPackPublishing.mediaNotice(files))
            }
            HStack {
                FilmSetupButton(session: session, operation: operation, route: review.route)
                TextField("Hub model repos, separated by commas", text: $renderRepos)
                Button("Approve and render both takes") {
                    approve(proposal, review: review, publication: publication)
                }
                .buttonStyle(.borderedProminent)
                .disabled(!missing.isEmpty || session.busy || session.editing)
            }
            if let first = missing.first { Text(first.title) }
        }
        .font(.callout)
        .task(id: operation) { await session.loadFilmConnections(operation) }
    }

    private func prepare(_ proposal: ShotReveal) {
        guard busy == nil, !store.isReadOnly, session.flushShots() else { return }
        problem = nil
        busy = "Checking the Serverless price…"
        Task { @MainActor in
            defer { busy = nil }
            do {
                if session.gpu.provider == nil { session.configureGPU() }
                let quote = try await proposal.review(selected: selected, session: session, project: project)
                await session.filmAccounts.refresh(session, route: quote.route)
                review = quote
            } catch { problem = StudioSession.describe(error) }
        }
    }

    private func reset() {
        selected.removeAll()
        review = nil
        reply = nil
        rehearsal = nil
        problem = nil
    }

    private func choice(_ candidate: Int) -> Binding<Bool> {
        Binding(get: { selected.contains(candidate) }, set: { include in
            review = nil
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

    private func approve(
        _ proposal: ShotReveal, review: ShotReveal.Review, publication: RefPackPublishing.Review?
    ) {
        guard review.selected == selected, !session.editing, !store.isReadOnly, session.flushShots() else { return }
        guard let token = session.checkedRenderToken(
            for: review.route, privateInputs: !proposal.renderPlan.routes.isEmpty
        ) else {
            problem = "Your saved connection changed. Check filmmaking setup before rendering."
            return
        }
        let repositories = renderRepos
        let catalog = store.catalog
        if session.perform("Preparing two reveals…", usesPod: false, operation: {
            try await proposal.queue(
                review, session: session, project: project, catalog: catalog,
                token: token, repositories: repositories, publication: publication
            )
        }) {
            session.shotStep = .takes
            dismiss()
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
