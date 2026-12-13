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
    @State private var finishes: [TakeRecord] = []
    @State private var edit = SceneEdit()
    @State private var selected: UUID?
    @State private var choosing: UUID?
    @State private var loadError: String?
    @State private var cockpitIssue: String?
    @State private var live = H3CockpitLiveFeed()
    @State private var previewTakeID: UUID?
    @State private var renderError: String?
    @State private var reviewingServerless = false
    @State private var readToken = ""
    @AppStorage("ConceptStudio.renderHubRepositories") private var renderRepos = ""

    private var jobs: [ComputeJob] {
        session.compute.jobs.records.filter {
            guard case let .productionTake(sceneID, shotID) = $0.request else { return false }
            return sceneID == scene.id && shotID == shot.id && $0.originPath == project.directory.standardizedFileURL
                .path
        }
    }

    private var finishJobs: [ComputeJob] {
        session.compute.jobs.records.filter {
            $0.request == .productionFinish(sceneID: scene.id, shotID: shot.id)
                && $0.originPath == project.directory.standardizedFileURL.path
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
        if let draft, draft.writtenShot == nil, let prompt = shot.prompt, prompt.sceneRevision != scene.revision {
            reasons.append("Write the prompt again on the stage to include the current blocking.")
        }
        if let draft {
            if !draft.hasValidDuration(for: shot) {
                reasons.append(ShotPlan.durationError)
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
            planned: draft?.hasShotText(for: shot) == true,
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
        VStack(alignment: .leading, spacing: 0) {
            stepContent
            if !session.demoMode, !store.isReadOnly {
                HStack {
                    if let job = jobs
                        .first(where: { $0.externalEndpoint?.host == "api.runpod.ai" && $0.state.occupiesGPU }) {
                        Text(job.detail)
                        Spacer()
                        Button("Stop serverless take") {
                            if let take = takes.first(where: { $0.id == job.id }) { stopTake(take) }
                        }
                        .disabled(job.remoteID == nil)
                    } else {
                        Spacer()
                        Button("Render on RunPod Serverless…") {
                            if session.gpu.provider == nil { session.configureGPU() }
                            guard session.gpu.provider is RunPodProvider else {
                                session.errorMessage = "Connect RunPod in Settings to render serverless."
                                return
                            }
                            readToken = (try? session.keyStore.read(session.gpu.renderTokenKey)) ?? ""
                            reviewingServerless = true
                        }.disabled(!canRender || session.busy).help(renderBlockedReason ?? "")
                    }
                }.padding(8)
            }
            status
        }
        .sheet(isPresented: $reviewingServerless) {
            serverlessSheet.onDisappear { readToken = "" }
                .task { if !session.demoMode, !session.huggingFace.isConnected { await session.huggingFace.load() } }
        }
        .instantPrintGround()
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
                draft = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
            } catch { loadError = StudioSession.describe(error) }
        }
        .onChange(of: livePrompt, initial: true) { _, prompt in
            if let prompt {
                previewTakeID = prompt.client
                live.start(server: prompt.server, clientID: prompt.client, promptID: prompt.prompt)
            } else {
                // Keep the last received frame during download, until the movie replaces it.
                let collecting = jobs.contains { $0.id == previewTakeID && $0.state == .collecting }
                live.stop(keepingPreview: collecting)
                if !collecting { previewTakeID = nil }
            }
        }
        .onDisappear { live.stop() }
        .onChange(of: jobs + finishJobs, initial: true) { _, _ in refreshTakes() }
        .onChange(of: store.historyRestores) { _, _ in followHistory() }
    }

    private func followHistory() {
        guard var updated = draft, !store.isReadOnly,
              let restored = store.document.scenes.first(where: { $0.id == scene.id })?.shots
                  .first(where: { $0.id == shot.id }),
              updated.followHistory(to: restored) else { return }
        save(updated)
    }

    private var livePrompt: ShotLivePrompt? {
        guard !store.isReadOnly else { return nil }
        let rental = session.compute.rental
        return ShotLivePrompt(
            job: jobs.first(where: { $0.state.occupiesGPU }),
            podID: rental.renderLease?.id,
            server: rental.renderLease?.endpoint
        )
    }

    @ViewBuilder private var stepContent: some View {
        if session.shotStep == .takes {
            ShotTakesStep(
                session: session, project: project, scene: scene, takes: takes, finishes: finishes,
                selected: $selected, chosen: chosen, placed: placed, readOnly: store.isReadOnly, live: live,
                liveTakeID: previewTakeID, choosing: choosing != nil,
                nextShot: nextShot,
                choose: chooseTake, review: { reviewTake($0) }, repair: { reviewTake($0, openingRepair: true) },
                stop: stopTake
            )
            .onDisappear {
                ShotTakeVisits.record(
                    takes,
                    projectID: project.id,
                    sceneID: scene.id,
                    shotID: shot.id,
                    defaults: session.preferences
                )
            }
        } else if let draft {
            let plan = Binding(get: { self.draft ?? draft }, set: { save($0) })
            switch session.shotStep {
            case .setup:
                ShotSetupStep(
                    session: session,
                    project: project,
                    store: store,
                    scene: scene,
                    shot: shot,
                    takes: takes,
                    plan: plan,
                    changeFrame: changeFrame
                )
            case .cast:
                ShotCastStep(session: session, project: project, store: store, shot: shot, plan: plan)
            case .staging:
                ShotStagingStep(
                    session: session,
                    project: project,
                    edit: edit,
                    store: store,
                    scene: scene,
                    shot: shot,
                    plan: plan,
                    advanced: session.advancedUser,
                    editBlocking: editBlocking
                )
            case .takes: EmptyView()
            }
        }
    }

    @ViewBuilder private var status: some View {
        if session.shotStep == .takes {
            if needsJobCheck || !issues.isEmpty {
                Divider()
                HStack {
                    if !issues.isEmpty {
                        Button("Review shot issues") { session.errorMessage = issues.joined(separator: "\n") }
                    }
                    if renderError != nil { Button("Check again") { renderError = nil } }
                    if needsJobCheck { Button("Check job") { session.workspace = .compute } }
                }.padding(10)
            }
        } else if draft?.hasShotText(for: shot) == false || !issues.isEmpty || [
            .queued,
            .preparing,
            .rendering,
            .failed,
            .blocked,
        ].contains(presentation.state) {
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                if presentation.state != .blocked || issues.isEmpty || needsJobCheck {
                    Text(presentation.detail).font(.callout)
                }
                if draft?.hasShotText(for: shot) == false, presentation.state != .empty {
                    Text(ShotPlan.emptyShotMessage).font(.callout)
                }
                ForEach(issues, id: \.self) { Text($0).font(.callout) }
                if presentation.state == .rendering, let progress = live.progress {
                    Text(progress).font(.callout.bold()).monospacedDigit()
                }
                HStack {
                    if !issues.isEmpty {
                        Button("Edit shot plan", action: editBlocking)
                        Button(issues.count == 1 ? "Fix 1 issue" : "Fix \(issues.count) issues") {
                            session.errorMessage = issues.joined(separator: "\n")
                        }
                        if renderError != nil { Button("Check again") { renderError = nil } }
                    }
                    if needsJobCheck || !issues.isEmpty || [.queued, .preparing, .rendering]
                        .contains(presentation.state) {
                        Button(needsJobCheck ? "Check job" : "Open Compute") { session.workspace = .compute }
                    }
                    if presentation.state == .failed {
                        if let failed = takes.last(where: { $0.execution.state == .failed }), failed.repair != nil {
                            Button("Retry repair…") { reviewTake(failed.id) }.disabled(store.isReadOnly)
                        } else {
                            Button("Retry", action: enqueue).disabled(!canRender)
                        }
                    }
                }
            }.padding(10)
        }
    }

    private var needsJobCheck: Bool {
        [.unknown, .retained].contains(presentation.job?.state)
    }

    private var footer: ShotPrimaryAction.Action {
        var title = "Render"
        if let draft, let estimate = ShotRenderEstimate.current(
            takes: takes, plan: draft, shot: shot, scene: scene, project: project, rental: session.compute.rental
        ) {
            title += " · ~" + estimate.price
        }
        return .init(
            title: title,
            context: shot.name,
            detail: session.shotStep.title,
            disabled: !canRender,
            disabledReason: renderBlockedReason,
            run: enqueue
        )
    }

    private func chooseTake(_ take: TakeRecord) {
        guard !store.isReadOnly else { return }
        if take.id.uuidString != chosen {
            choosing = take.id
        } else if placed {
            session.openScene(scene.id, shotID: shot.id, edit: true)
        } else {
            do {
                try project.addToScene(shotID: shot.id, sceneID: scene.id)
                refreshTakes()
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
    }

    private func stopTake(_ take: TakeRecord) {
        guard !store.isReadOnly, let job = jobs.first(where: { $0.id == take.id }) else { return }
        Task {
            do {
                if job.state == .waiting {
                    try session.compute.jobs.cancelWaiting(job.id)
                } else if let endpoint = take.execution.renderEndpoint, let id = job.remoteID,
                          let provider = session.gpu.provider as? RunPodProvider,
                          try session.gpu.renderEndpoint(H3VideoVariant(graph: take.request.graph)) == endpoint {
                    try await RunPodServerless(key: provider.key, transport: provider.transport).cancel(
                        id,
                        on: endpoint
                    )
                    try session.compute.jobs.confirmStopRequest(job.id)
                    if !session.busy { session.checkComputeJob(job) }
                } else if let prompt = livePrompt, prompt.client == take.id {
                    let client = try CockpitComfyClient(baseURL: prompt.server)
                    if try await client.stop(promptID: prompt.prompt) {
                        try session.compute.jobs.confirmStopRequest(job.id)
                    }
                    if !session.busy, let current = jobs.first(where: { $0.id == take.id }) {
                        session.checkComputeJob(current)
                    }
                } else {
                    throw StudioError.message("Open Compute to reconnect to this take’s GPU.")
                }
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
    }

    private func nextShot() {
        if let index = scene.shots.firstIndex(where: { $0.id == shot.id }), index + 1 < scene.shots.count {
            session.openScene(scene.id, shotID: scene.shots[index + 1].id)
        } else { session.openScene(scene.id, edit: true) }
    }

    func refreshTakes() {
        do {
            if !store.isReadOnly, session.compute.store.failure == nil {
                takes = try session.compute.jobs.shotTakes(in: project, sceneID: scene.id, shotID: shot.id)
                finishes = try session.compute.jobs.takeFinishes(in: project, sceneID: scene.id, shotID: shot.id)
            } else {
                finishes = try project.takeFinishes(sceneID: scene.id, shotID: shot.id)
                takes = try project.takes(sceneID: scene.id, shotID: shot.id)
            }
            // The queue can report GPU activity before the collection loop updates the take receipt.
            for index in takes.indices {
                if let job = jobs.first(where: { $0.id == takes[index].id }), job.state.occupiesGPU {
                    takes[index].execution.state = job.state
                }
            }
            if livePrompt == nil, let previewTakeID,
               !jobs.contains(where: { $0.id == previewTakeID && $0.state == .collecting }) {
                live.stop()
                self.previewTakeID = nil
            }
            edit = try project.edit(for: scene.id)
        } catch { loadError = StudioSession.describe(error) }
        do {
            try project.checkPendingCockpitTake()
            cockpitIssue = nil
        } catch { cockpitIssue = StudioSession.describe(error) }
    }

    func reviewTake(_ id: UUID, openingRepair: Bool = false) {
        review(.init(
            project: project,
            scene: scene,
            shot: shot,
            takes: takes,
            selected: id,
            readOnly: store.isReadOnly,
            openingRepair: openingRepair
        ) { _ in refreshTakes() })
    }

    private func persist(_ plan: ShotPlan) throws {
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
    }

    private func changeFrame(aspect: ShotAspect?, megapixels: Double?) {
        guard var updated = draft else { return }
        do {
            try updated.setFrame(for: shot, aspect: aspect, megapixels: megapixels, in: store, persist: persist)
            draft = updated
            renderError = nil
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    func save(_ changed: ShotPlan) {
        guard !store.isReadOnly else { return }
        do {
            try persist(changed)
            draft = changed
            renderError = nil
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}

extension ShotPage {
    func enqueue() {
        enqueue(serverlessToken: nil)
    }

    private func enqueue(serverlessToken: String?) {
        guard canRender, let draft, session.flushShots() else { return }
        session.perform("Preparing \(shot.name) for Compute…", gate: serverlessToken == nil ? .edit : .run) {
            do {
                let estimate = ShotRenderEstimate.current(
                    takes: takes,
                    plan: draft,
                    shot: shot,
                    scene: scene,
                    project: project,
                    rental: session.compute.rental
                )
                var frozen = try await project.freezeTake(
                    scene: scene,
                    shot: shot,
                    plan: draft,
                    catalog: store.catalog,
                    runNamer: session.demoMode ? nil : TakeRunNamer(keys: session.keyStore, chatGPT: session.chatGPT),
                    writePrompts: session.shotPromptWriter(for: draft.recipe(for: shot)),
                    adapterFolder: session.adapterLibrary.resolve
                )
                if let serverlessToken {
                    try await session.submitHubRender(
                        frozen, project: project, sceneID: scene.id, repositories: renderRepos, token: serverlessToken
                    )
                    return
                }
                if let estimate {
                    frozen.cost.quotedJobUSD = estimate.dollars
                    frozen.cost.quoteBasis = estimate.description
                }
                try Task.checkCancellation()
                try session.compute.jobs.enqueueTakes(
                    [frozen],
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
            session.message = "Queued 1 take for \(shot.name)."
            if session.compute.rental.renderLease == nil, !session.compute.rental.mayBeBilling {
                session.showRenderQuote = true
                session.workspace = .compute
            } else { session.compute.jobs.ready() }
        }
    }
}

private extension ShotPage {
    var canRender: Bool {
        renderBlockedReason == nil
    }

    /// Why Render is unavailable, shown on the disabled buttons.
    var renderBlockedReason: String? {
        if store.isReadOnly { return "This scene is read-only." }
        if session.editing { return "Wait for the current action to finish." }
        if draft?.hasShotText(for: shot) != true {
            return ShotPlan.emptyShotMessage + " Write the shot on Setup first."
        }
        if let issue = issues.first {
            return issues.count == 1 ? issue : "\(issues.count) shot issues to fix first. " + issue
        }
        return nil
    }

    var serverlessSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Render one take on RunPod").font(.title2)
            Text(
                "One 96 GB worker at up to \(StudioMoney.perHour(H3VideoVariant.maximumRate)). "
                    + "The job times out after \(Int(H3VideoVariant.timeout / 60)) minutes. "
                    + "Startup and five seconds of idle time are also billed. The queue scales to zero."
            )
            Text(
                "ConceptStudio creates a queue for the selected checkpoint on your RunPod account. "
                    + "The worker reads your adapter and RefPack files directly from Hugging Face."
            )
            Text(
                "You need three things:\n"
                    + "1. A Hugging Face read token, pasted below. It is separate from the Hugging Face sign-in "
                    + "in Settings.\n"
                    + "2. Access to the gated render model for that token’s account. Request it on the model "
                    + "page (link below).\n"
                    + "3. Every adapter this shot uses on the Hub, in a repo the token can read. RefPacks built "
                    + "here are uploaded for you when the worker cannot find them."
            )
            .fixedSize(horizontal: false, vertical: true)
            if let draft {
                let pending = project.refPacksPendingPublication(for: draft.routes)
                if !pending.isEmpty {
                    let bytes = pending.flatMap(RefPackPublishing.pending).reduce(0) { $0 + $1.bytes }
                    let size = ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
                    let owner = session.huggingFace.username
                    let names = pending.map(\.name).joined(separator: ", ")
                    Label(
                        "Only on this Mac: \(names) (\(size)). Any the worker cannot find in your repos upload "
                            + "first to your private repo \(owner ?? "your-name")/\(RefPackPublishing.repoName). "
                            + "A RefPack holds recognisable pictures of what it shows. "
                            + (owner == nil
                                ? "Sign in to Hugging Face in Settings to allow that."
                                : "A fine-grained read token needs that repo added."),
                        systemImage: "arrow.up.circle"
                    )
                    .fixedSize(horizontal: false, vertical: true)
                }
                let variant = H3VideoVariant(hasRefPack: draft.routes.contains { $0.method == .refpack })
                ForEach(draft.routes) { route in
                    if let warning = project.adapterVariantWarning(for: route, takeVariant: variant) {
                        Label(route.slug + " · " + warning, systemImage: "exclamationmark.triangle")
                    }
                }
            }
            TextField("Hub model repos, separated by commas", text: $renderRepos)
            Text(
                "Use owner/name or owner/name@revision. Imports and published runs are automatic."
            )
            .font(.caption)
            SecureField("Hugging Face read token", text: $readToken)
            Text(
                "Saved in Keychain and as a RunPod secret. "
                    + "The token must be able to read the gated render model and your asset repos."
            )
            .font(.caption)
            HStack {
                Link(
                    "Render model access",
                    destination: URL(string: "https://huggingface.co/" + H3VideoVariant.repo)!
                )
                Spacer()
                Button("Cancel") { reviewingServerless = false }
                Button("Render one take") {
                    reviewingServerless = false
                    enqueue(serverlessToken: readToken)
                }.disabled(readToken.isEmpty).help(readToken.isEmpty ? "Paste a Hugging Face read token first." : "")
            }
        }.padding(24).frame(width: 520)
    }
}
