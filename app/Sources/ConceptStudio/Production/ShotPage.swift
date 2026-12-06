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
    @State private var inspectTake = false
    @State private var loadError: String?
    @State private var pendingLegacy: [UUID] = []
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
        takes.filter { $0.playableOutput != nil && $0.execution.state == .done }
    }

    private var chosen: String? {
        edit.chosenTakeByShot[shot.id]
    }

    private var placed: Bool {
        edit.placements.contains { $0.shotID == shot.id }
    }

    private var issues: [String] {
        var reasons = [loadError, renderError].compactMap(\.self)
        if !pendingLegacy.isEmpty {
            reasons
                .append(
                    "Collect the take in its original Cockpit, then copy its completed receipt here."
                )
        }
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
                    ShotPlanStrip(store: store, scene: scene, shot: shot, edit: editBlocking)
                    HStack {
                        Text("Takes").font(.title2.bold())
                        Spacer()
                        if !playable.isEmpty { Button("Compare in Take review") { openReview() } }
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
                    legacyResults
                }.padding(18).frame(maxWidth: .infinity, alignment: .leading)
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
                        TakeSettingsDetails(take: take, projectDirectory: project.directory)
                    } else if let draft {
                        ShotInspector(
                            session: session,
                            project: project,
                            store: store,
                            scene: scene,
                            shot: shot,
                            takes: takes,
                            plan: Binding(get: { self.draft ?? draft }, set: save)
                        )
                        if !playable.isEmpty {
                            Button("Render more takes") { enqueue() }
                                .disabled(!issues.isEmpty || session.busy || shot.prompt == nil)
                        }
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
            }.frame(minWidth: 235, idealWidth: 285, maxWidth: 380)
        }
        .environment(\.colorScheme, .light)
        .preference(key: ShotPrimaryAction.self, value: primary)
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
        .onDisappear { live.stop() }
        .onChange(of: jobs, initial: true) { _, _ in refreshTakes() }
    }

    private var livePrompt: ShotLivePrompt? {
        guard session.busy else { return nil }
        let rental = session.compute.rental
        return ShotLivePrompt(
            job: jobs.first(where: { $0.state.occupiesGPU }),
            podID: rental.receipt?.id,
            server: rental.readyURL
        )
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Menu {
                    ForEach(scene.shots) { other in Button(other.name) { store.selectShot(other.id) } }
                    Divider()
                    Button("Plan another shot on the stage", action: editBlocking)
                } label: {
                    Text("Shots · \((scene.shots.firstIndex { $0.id == shot.id } ?? 0) + 1) of \(scene.shots.count)")
                }
                .fixedSize()
                Spacer()
                Text(presentation.state.title).font(.caption.bold()).padding(.horizontal, 9).padding(.vertical, 3)
                    .background(
                        presentation.state == .blocked || presentation.state == .failed
                            ? InstantPrint.attention : InstantPrint.chip,
                        in: RoundedRectangle(cornerRadius: 4)
                    )
            }
            Text(shot.name).font(InstantPrint.display(size: 28))
            Text("Plan one generation, compare the takes it gives you, and choose the one the scene uses.")
                .foregroundStyle(.secondary)
            Text(presentation.detail).font(.callout)
            if presentation.state == .rendering, let progress = live.progress {
                Text(progress).font(.callout.bold()).monospacedDigit()
            }
        }
    }

    private func takePrint(_ take: TakeRecord, number: Int) -> some View {
        Button {
            selected = take.takeID
            inspectTake = true
        } label: {
            PrintPanel(padding: 6) {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .topLeading) {
                        if let output = take.playableOutput,
                           let url = ReferenceAssetCatalog.safeRelativeURL(
                               output.relativePath,
                               base: project.directory
                           ) {
                            PhotoView(url: url, fill: true)
                        } else { Image(systemName: "film").frame(maxWidth: .infinity, maxHeight: .infinity) }
                        if chosen == take.takeID.uuidString { TakeChosenMark() }
                    }.frame(height: 122).background(InstantPrint.chip).clipped()
                    Text("Take \(number)").font(.headline)
                    Text("\(take.request.recipeID.title) · seed \(String(take.request.seed))")
                        .font(.caption).monospacedDigit()
                    Text(take.execution.failure ?? take.execution.state.label).font(.caption)
                }.foregroundStyle(InstantPrint.ink)
            }.overlay {
                if selected == take.takeID {
                    RoundedRectangle(cornerRadius: 5).strokeBorder(InstantPrint.developer, lineWidth: 2)
                }
            }
        }.buttonStyle(.plain).accessibilityAddTraits(selected == take.takeID ? .isSelected : [])
    }

    private var legacyResults: some View {
        ForEach(shot.results) { result in
            if let url = ReferenceAssetCatalog.safeRelativeURL(result.path, base: project.directory),
               FileManager.default.fileExists(atPath: url.path) {
                PrintPanel(padding: 8) {
                    TrainingTargetPreview(url: url).frame(height: 120)
                    Text("\(url.lastPathComponent) · Settings unavailable").font(.caption)
                }
            }
        }
    }

    private var primary: ShotPrimaryAction.Action {
        switch presentation.state {
        case .planned, .failed:
            return .init(
                title: presentation.state == .failed ? "Retry" : "Render \(draft?.takeCount ?? 1) takes",
                disabled: session.busy || draft == nil,
                run: enqueue
            )
        case .queued, .preparing, .rendering:
            return .init(title: "Open Compute") { session.workspace = .compute }
        case .chosen:
            return .init(title: placed ? "Next shot" : "Add to scene") {
                if placed { nextShot() } else {
                    do {
                        try project.addToScene(shotID: shot.id, sceneID: scene.id); refreshTakes()
                    } catch { session.errorMessage = StudioSession.describe(error) }
                }
            }
        case .arrived: return .init(title: "Review takes", run: openReview)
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

    private func nextShot() {
        if let index = scene.shots.firstIndex(where: { $0.id == shot.id }), index + 1 < scene.shots.count {
            store.selectShot(scene.shots[index + 1].id)
        } else { session.openScene(scene.id, edit: true) }
    }

    private func refreshTakes() {
        do {
            if session.compute.store.failure == nil {
                takes = try session.compute.jobs.shotTakes(in: project, sceneID: scene.id, shotID: shot.id)
            } else {
                takes = try project.takes(sceneID: scene.id, shotID: shot.id)
            }
            edit = try project.edit(for: scene.id)
            pendingLegacy = try project.pendingCockpitAttempts(sceneID: scene.id)
        } catch { loadError = StudioSession.describe(error) }
    }

    private func openReview() {
        guard let id = playable.first(where: { $0.takeID == selected })?.takeID ?? playable.last?.takeID else { return }
        review(.init(project: project, scene: scene, shot: shot, takes: takes, selected: id) { _ in refreshTakes() })
    }

    private func save(_ changed: ShotPlan) {
        do {
            try project.savePlan(changed, sceneID: scene.id, shotID: shot.id)
            draft = changed
            renderError = nil
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private func enqueue() {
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
                    budget: session.compute.rental.spendingLimit
                )
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                renderError = StudioSession.describe(error)
                throw error
            }
            session.message = "Queued \(draft.takeCount) takes for \(shot.name)."
            if session.compute.rental.readyURL == nil, !session.compute.rental.mayBeBilling {
                session.showRenderQuote = true
                session.workspace = .compute
            } else { session.compute.jobs.ready() }
        }
    }
}
