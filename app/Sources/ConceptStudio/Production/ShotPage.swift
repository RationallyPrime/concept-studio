import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct ShotPage: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let editBlocking: () -> Void
    let review: (ShotReviewSelection) -> Void
    @State private var draft: ShotPlan?
    @State private var takes: [TakeRecord] = []
    @State private var edit = SceneEdit()
    @State private var selected: UUID?
    @State private var choosing: UUID?
    @State private var triggerWords: [String] = []
    @State private var inspectTake = false
    @State private var loadError: String?
    @State private var cockpitIssue: String?
    @State private var live = H3CockpitLiveFeed()
    @State private var renderError: String?

    private var jobs: [ComputeJob] {
        session.compute.jobs.records.filter {
            guard case let .productionTake(sceneID, shotID) = $0.request else { return false }
            return sceneID == scene.id && shotID == shot.id && $0.originPath == project.directory.standardizedFileURL
                .path
        }
    }

    private var playable: [TakeRecord] {
        takes.filter { $0.completedMovie != nil }
    }

    private var chosen: String? {
        edit.chosenTakeByShot[shot.id]
    }

    private var placed: Bool {
        edit.placements.contains { $0.shotID == shot.id }
    }

    private var issues: [String] {
        var reasons = [loadError, renderError, cockpitIssue].compactMap(\.self)
        if let prompt = shot.prompt, prompt.sceneRevision != scene.revision {
            reasons.append("Write the prompt again on the stage to include the current blocking.")
        }
        if let draft {
            if !draft.recipeID.accepts(seconds: draft.duration(for: shot)) {
                reasons.append("Choose the recipe that covers this shot duration.")
            }
            reasons += project.routeIssues(
                scene: scene,
                shot: shot,
                plan: draft,
                adapterFolder: session.adapterLibrary.resolve
            )
        }
        let rental = session.compute.rental
        if rental.mayBeBilling, let receipt = rental.receipt, let policy = receipt.protection, let id = receipt.id,
           let spent = receipt.observedSpendUSD, spent >= rental.effectiveSpendingLimit(for: id, policy: policy) {
            reasons.append("The render pod has reached its approved cap. Review the limit in Compute.")
        }
        return reasons
    }

    private var renderStartup: String? {
        let compute = session.compute
        guard compute.rental.mayBeBilling, compute.rental.readyURL == nil,
              let first = compute.jobs.records.first(where: { $0.state == .waiting }),
              jobs.contains(where: { $0.id == first.id })
        else { return nil }
        let status = compute.presentation(at: .now)
        return status.state == .preparing ? "Billing during startup. " + status.detail : nil
    }

    private var presentation: ShotPresentation {
        ShotPresentation(
            planned: !(shot.prompt?.text.isEmpty ?? true),
            jobs: jobs,
            issues: issues,
            startup: renderStartup,
            abandonedFailure: takes.last.flatMap { take in
                guard take.execution.state == .failed, !jobs.contains(where: { $0.id == take.id }) else { return nil }
                return take.execution.failure
            },
            arrived: !playable.isEmpty,
            chosen: chosen != nil
        )
    }

    var body: some View {
        HSplitView {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    header
                    let bound = project.assets
                        .filter { asset in draft?.routes.contains { $0.slug == asset.slug } == true }
                    ShotPlanStrip(
                        store: store,
                        scene: scene,
                        shot: shot,
                        assets: bound,
                        triggers: triggerWords,
                        edit: editBlocking
                    )
                    .task(id: bound.compactMap(\.adapterID)) { loadTriggers(in: bound) }
                    HStack(alignment: .firstTextBaseline, spacing: 4) {
                        Text("Takes").font(.headline)
                        if !newIDs.isEmpty {
                            Text("· \(newIDs.count) new since you last looked").font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if !playable.isEmpty {
                            Button { openReview() } label: { Text("Compare in Take review").underline() }
                                .buttonStyle(.plain).font(.subheadline.weight(.semibold))
                        }
                    }
                    if takes.isEmpty {
                        Text("Rendered takes will appear here.").foregroundStyle(.secondary)
                    } else {
                        LazyVGrid(columns: [GridItem(.adaptive(minimum: 170), spacing: 12)], spacing: 12) {
                            ForEach(Array(takes.enumerated()), id: \.element.takeID) { index, take in
                                takePrint(take, number: index + 1)
                            }
                        }
                    }
                }.padding(.leading, 26).padding(.trailing, 21).padding(.vertical, 20).frame(
                    maxWidth: .infinity,
                    alignment: .leading
                )
            }.frame(minWidth: 300)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if let take = takes.first(where: { $0.takeID == selected }), inspectTake {
                        Button("Back to render settings") { inspectTake = false }
                        if !take.outputs.isEmpty {
                            Text("Delivered files").font(.headline)
                            ForEach(take.outputs, id: \.relativePath) { output in
                                if let url = ReferenceAssetCatalog.safeRelativeURL(
                                    output.relativePath,
                                    base: project.directory
                                ) {
                                    Button(url.lastPathComponent) {
                                        NSWorkspace.shared.activateFileViewerSelecting([url])
                                    }
                                    .help(output.role.rawValue + " · SHA-256 " + output.digest)
                                }
                            }
                        }
                        if take.repair != nil, take.execution.state == .failed {
                            Button("Retry repair…") { reviewTake(take.id) }
                        }
                        TakeSettingsDetails(take: take, projectDirectory: project.directory)
                    } else if let draft {
                        ShotInspector(
                            session: session,
                            project: project,
                            store: store,
                            scene: scene,
                            shot: shot,
                            takes: takes,
                            plan: Binding(get: { self.draft ?? draft }, set: { save($0) })
                        )
                    }
                    if !issues.isEmpty {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(issues, id: \.self) { Text($0).font(.callout) }
                            Button("Edit shot plan", action: editBlocking)
                            Button("Open Compute") { session.workspace = .compute }
                            if renderError != nil { Button("Check again") { renderError = nil } }
                        }.padding(10).background(InstantPrint.attentionWash).foregroundStyle(InstantPrint.attentionText)
                    }
                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
            }.frame(minWidth: 255, idealWidth: 318, maxWidth: 350)
                .background(StudioStyle.canvas)
        }
        .background(InstantPrint.ground)
        .preference(key: ShotPrimaryAction.self, value: footer)
        .modifier(TakeChoiceModifier(
            project: project,
            sceneID: scene.id,
            shotID: shot.id,
            requested: $choosing,
            onChoose: { _ in refreshTakes() },
            onError: { session.errorMessage = StudioSession.describe($0) }
        ))
        .onAppear {
            do {
                draft = try project.plan(sceneID: scene.id, shot: shot)
            } catch { loadError = StudioSession.describe(error) }
        }
        .onChange(of: livePrompt, initial: true) { _, prompt in
            if let prompt {
                live.start(server: prompt.server, clientID: prompt.client, promptID: prompt.prompt)
            } else { live.stop() }
        }
        .onDisappear {
            live.stop()
            ShotTakeVisits.record(
                takes,
                projectID: project.id,
                sceneID: scene.id,
                shotID: shot.id,
                defaults: session.preferences
            )
        }
        .onChange(of: jobs, initial: true) { _, _ in refreshTakes() }
    }

    private var livePrompt: ShotLivePrompt? {
        guard session.busy else { return nil }
        let rental = session.compute.rental
        return ShotLivePrompt(
            job: jobs.first(where: { $0.state.occupiesGPU }),
            podID: rental.renderLease?.id,
            server: rental.renderLease?.endpoint
        )
    }

    @State private var newIDs: Set<UUID> = []

    private var header: some View {
        let plan = draft ?? ShotPlan.suggested(for: shot)
        let ordinal = (scene.shots.firstIndex { $0.id == shot.id } ?? 0) + 1
        let seconds = plan.duration(for: shot).formatted(.number.precision(.fractionLength(0 ... 2)))
        return VStack(alignment: .leading, spacing: 3) {
            Menu {
                ForEach(scene.shots) { other in Button(other.name) { store.selectShot(other.id) } }
                Divider()
                Button("Plan another shot on the stage", action: editBlocking)
                if !playable.isEmpty, presentation.state != .chosen {
                    Button(renderTitle) { enqueue() }
                        .disabled(session.busy || !issues.isEmpty || draft == nil || shot.prompt == nil)
                }
                if placed { Button("Next shot") { nextShot() } }
            } label: {
                Text("Shots › \(ordinal) of \(scene.shots.count) · \(plan.recipeID.title), \(seconds) s")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
            .font(.system(size: 12.5)).foregroundStyle(.secondary).help("Switch shots")
            Text(shot.name).font(.system(size: 24, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text("Plan one generation, compare the takes it gives you, and choose the one the scene uses.")
                .font(.system(size: 14)).foregroundStyle(.secondary)
            if [.queued, .preparing, .rendering, .failed].contains(presentation.state) {
                Text(presentation.detail).font(.callout)
            }
            if presentation.state == .rendering, let progress = live.progress {
                Text(progress).font(.callout.bold()).monospacedDigit()
            }
        }
    }

    private func takePrint(_ take: TakeRecord, number: Int) -> some View {
        let isChosen = chosen == take.id.uuidString
        let url = take.completedMovie.flatMap { ReferenceAssetCatalog.safeRelativeURL(
            $0.relativePath,
            base: project.directory
        ) }
        return ShotTakePrint(
            take: take, number: number, movie: url, chosen: isChosen, placed: placed, selected: selected == take.id,
            isNew: newIDs.contains(take.id), inspect: { selected = take.id; inspectTake = true },
            choose: {
                if isChosen {
                    if placed { session.openScene(scene.id, shotID: shot.id, edit: true) } else {
                        do {
                            try project.addToScene(shotID: shot.id, sceneID: scene.id)
                            refreshTakes()
                        } catch { session.errorMessage = StudioSession.describe(error) }
                    }
                } else { choosing = take.id }
            },
            repair: { reviewTake(take.id, openingRepair: true) }, choosing: choosing != nil
        )
    }
}

private extension ShotPage {
    var footer: ShotPrimaryAction.Action {
        var action = primary
        action.context = shot.name
        let count = "\(takes.count) \(takes.count == 1 ? "take" : "takes")"
        switch presentation.state {
        case .chosen:
            action.detail = takes.firstIndex { $0.id.uuidString == chosen }
                .map { count + " · take \($0 + 1) chosen" } ?? count
        case .arrived: action.detail = count + " · ready to review"
        case .preparing, .queued, .rendering, .blocked, .failed, .planned, .empty:
            action.detail = takes.isEmpty ? presentation.state.title : presentation.state.title + " · " + count
        }
        return action
    }

    var renderTitle: String {
        guard let draft else { return "Render takes" }
        let title = "Render \(draft.takeCount) " + (takes.isEmpty ? (draft.takeCount == 1 ? "take" : "takes") : "more")
        if let estimate = ShotRenderEstimate.current(
            takes: takes,
            plan: draft,
            shot: shot,
            sceneRevision: scene.revision,
            rental: session.compute.rental
        ) {
            return title + " · ~" + estimate.price
        }
        return title
    }

    var primary: ShotPrimaryAction.Action {
        switch presentation.state {
        case .arrived: return .init(title: "Review takes") { openReview() }
        case .planned, .failed, .chosen:
            if presentation.state == .failed,
               let failed = takes.last(where: { $0.execution.state == .failed }),
               failed.repair != nil {
                return .init(title: "Retry repair…") { reviewTake(failed.id) }
            }
            return .init(
                title: presentation.state == .failed ? "Retry" : renderTitle,
                disabled: session.busy || draft == nil,
                run: { enqueue() }
            )
        case .queued, .preparing, .rendering:
            return .init(title: "Open Compute") { session.workspace = .compute }
        case .empty: return .init(title: "Plan shot", run: { editBlocking() })
        case .blocked:
            if [.unknown, .retained].contains(presentation.job?.state) {
                return .init(title: "Check job") { session.workspace = .compute }
            }
            return .init(title: "Fix \(issues.count) issues") {
                inspectTake = false
                session.errorMessage = issues.joined(separator: "\n")
            }
        }
    }

    func loadTriggers(in assets: [ProductionAsset]) {
        triggerWords = assets.compactMap(\.adapterID).flatMap { (try? session.adapterLibrary.triggers(for: $0)) ?? [] }
    }

    func nextShot() {
        if let index = scene.shots.firstIndex(where: { $0.id == shot.id }), index + 1 < scene.shots.count {
            store.selectShot(scene.shots[index + 1].id)
        } else { session.openScene(scene.id, edit: true) }
    }

    func refreshTakes() {
        do {
            if session.compute.store.failure == nil {
                takes = try session.compute.jobs.shotTakes(in: project, sceneID: scene.id, shotID: shot.id)
            } else {
                takes = try project.takes(sceneID: scene.id, shotID: shot.id)
            }
            edit = try project.edit(for: scene.id)
            newIDs = Set(ShotTakeVisits.newTakes(
                in: takes,
                projectID: project.id,
                sceneID: scene.id,
                shotID: shot.id,
                chosen: chosen,
                defaults: session.preferences
            )
            .map(\.id))
        } catch { loadError = StudioSession.describe(error) }
        do {
            try project.checkPendingCockpitTake()
            cockpitIssue = nil
        } catch { cockpitIssue = StudioSession.describe(error) }
    }

    func openReview() {
        guard let id = playable.first(where: { $0.takeID == selected })?.takeID ?? playable.last?.takeID else { return }
        reviewTake(id)
    }

    func reviewTake(_ id: UUID, openingRepair: Bool = false) {
        review(.init(
            project: project,
            scene: scene,
            shot: shot,
            takes: takes,
            selected: id,
            openingRepair: openingRepair
        ) { _ in refreshTakes() })
    }

    func save(_ changed: ShotPlan) {
        do {
            try project.savePlan(changed, sceneID: scene.id, shotID: shot.id)
            draft = changed
            renderError = nil
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func enqueue() {
        guard let draft, session.flushShots(), issues.isEmpty else { return }
        session.perform("Preparing \(shot.name) for Compute…") {
            do {
                let estimate = ShotRenderEstimate.current(
                    takes: takes,
                    plan: draft,
                    shot: shot,
                    sceneRevision: scene.revision,
                    rental: session.compute.rental
                )
                var frozen = try await project.freezeTakes(
                    scene: scene,
                    shot: shot,
                    plan: draft,
                    catalog: store.catalog,
                    adapterFolder: session.adapterLibrary.resolve
                )
                if let estimate {
                    let count = Double(frozen.count)
                    for index in frozen.indices {
                        frozen[index].cost
                            .quotedJobUSD = (estimate.dollars.lowerBound / count) ...
                            (estimate.dollars.upperBound / count)
                        frozen[index].cost.quoteBasis = estimate.description
                    }
                }
                try Task.checkCancellation()
                try session.compute.jobs.enqueueTakes(
                    frozen,
                    sceneID: scene.id,
                    in: project,
                    budget: session.compute.rental.renderLease?.cap ?? session.compute.rental.spendingLimit
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                renderError = StudioSession.describe(error)
                throw error
            }
            session.message = "Queued \(draft.takeCount) takes for \(shot.name)."
            if session.compute.rental.renderLease == nil, !session.compute.rental.mayBeBilling {
                session.showRenderQuote = true
                session.workspace = .compute
            } else { session.compute.jobs.ready() }
        }
    }
}
