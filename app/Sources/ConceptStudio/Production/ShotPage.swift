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
    @State private var loadErrorIsUnreadableTakes = false
    @State private var cockpitIssue: String?
    @State private var live = H3CockpitLiveFeed()
    @State private var previewTakeID: UUID?
    @State private var renderError: String?
    @State private var showingServerless = false
    @State private var preparedKeys: LTXKeyReview?
    @State private var nativeShot: NativeH3Shot?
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

    private func requirements(for plan: ShotPlan) -> ShotRequirements {
        project.shotRequirements(
            scene: scene, shot: shot, plan: plan, edit: edit, adapterFolder: session.adapterLibrary.resolve
        )
    }

    private var issues: [String] {
        var reasons = [loadError, renderError, cockpitIssue].compactMap(\.self)
        if let draft, draft.writtenShot == nil, let prompt = shot.prompt, prompt.sceneRevision != scene.revision {
            reasons.append("Write the prompt again on the stage to include the current blocking.")
        }
        if let draft {
            reasons += requirements(for: draft).problems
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
                        if let serverlessIssue {
                            Text(serverlessIssue).font(.caption).foregroundStyle(.secondary)
                        } else if shot.model == .h3, session.shotStep != .setup, let draft {
                            ShotAccountSummary(session: session, project: project, shot: shot, plan: draft)
                        }
                        Button("Render on RunPod Serverless…", action: reviewServerless)
                            .disabled(serverlessIssue != nil || !canRender || session.busy)
                            .help(
                                serverlessIssue ?? renderBlockedReason
                                    ?? "Paid RunPod Serverless render. Reviews cost, Hugging Face permissions, "
                                    + "and any RefPack upload before submitting."
                            )
                    }
                }.padding(8)
            }
            status
        }
        .sheet(isPresented: $showingServerless) {
            ServerlessRenderSheet(
                session: session,
                project: project, draft: draft, model: shot.model, keys: preparedKeys,
                priorTakes: playable, nativeShot: nativeShot, renderRepos: $renderRepos,
                longTake: draft?.recipe(for: shot) == .longTake,
                onCancel: { showingServerless = false },
                onSubmit: { token, retainLatent, publication in
                    showingServerless = false
                    enqueue(
                        serverlessToken: token, retainLatent: retainLatent, publication: publication,
                        prepared: preparedKeys, native: retainLatent ? nil : nativeShot
                    )
                }
            )
        }
        .instantPrintGround()
        .preference(key: ShotPrimaryAction.self, value: footer)
        .modifier(TakeChoiceModifier(
            session: session,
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
            } catch {
                loadError = StudioSession.describe(error)
                loadErrorIsUnreadableTakes = false
            }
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
        .onChange(of: shot.model) { _, _ in renderError = nil }
        .onChange(of: store.historyRestores) { _, _ in followHistory() }
    }

    private func followHistory() {
        guard draft != nil, !store.isReadOnly,
              let current = store.document.scenes.first(where: { $0.id == scene.id }),
              let restored = current.shots.first(where: { $0.id == shot.id }) else { return }
        do {
            var updated = try project.plan(sceneID: current.id, shot: restored, scene: current)
            if updated.followHistory(to: restored) { try persist(updated) }
            draft = updated
        } catch { session.errorMessage = StudioSession.describe(error) }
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
                session: session,
                project: project, scene: scene, takes: takes, finishes: finishes,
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
                    requirements: requirements(for: draft),
                    changeFrame: changeFrame
                )
            case .cast:
                ShotCastStep(
                    session: session,
                    project: project, store: store, shot: shot, plan: plan, remove: removeAssignment
                )
            case .staging:
                VStack(alignment: .leading) {
                    ShotStagingStep(
                        session: session,
                        project: project, edit: edit, store: store, scene: scene, shot: shot,
                        plan: plan, advanced: session.advancedUser, editBlocking: editBlocking
                    )
                    ShotAnchorButton(project: project, shot: shot, plan: plan).disabled(store.isReadOnly)
                }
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
                        let failed = takes.last(where: { $0.execution.state == .failed })
                        if let advice = failed?.retryAdvice {
                            Text(advice)
                        } else if let failed, failed.repair != nil {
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
            help: "Queues this take for a paid RunPod GPU.",
            run: enqueue
        )
    }
}

extension ShotPage {
    private func chooseTake(_ take: TakeRecord) {
        guard !store.isReadOnly else { return }
        if take.id.uuidString != chosen {
            choosing = take.id
        } else if placed {
            session.openScene(scene.id, shotID: shot.id, edit: true)
        } else {
            do {
                try store.flush() // Blockout's latest order and length, which it saves after a short delay.
                try session.addToScene(shot.id, in: scene.id, of: project)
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
                } else if take.execution.renderEndpoint != nil {
                    try await session.requestHubStop(job.id)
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
            // Every take reads again: drop only the unreadable-takes message, not an error from another cause.
            if loadErrorIsUnreadableTakes {
                loadError = nil
                loadErrorIsUnreadableTakes = false
            }
        } catch {
            // Show the readable siblings, but keep the issue: recovery stopped, so Render stays blocked.
            let shown = try? project.readableTakes(sceneID: scene.id, shotID: shot.id)
            if let shown, shown.unreadable > 0 {
                takes = shown.takes
                loadError = ProductionProject.unreadableTakesNotice(shown.unreadable)
                    + " Rendering waits until they are fixed."
                loadErrorIsUnreadableTakes = true
            } else {
                loadError = StudioSession.describe(error)
                loadErrorIsUnreadableTakes = false
            }
        }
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

    private func removeAssignment(_ slug: String) {
        guard var updated = draft else { return }
        do {
            try updated.removeAssignment(slug, from: shot, in: store, project: project, persist: persist)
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

    func enqueue() {
        enqueue(serverlessToken: nil)
    }

    private func reviewServerless() {
        preparedKeys = nil
        nativeShot = draft.flatMap { NativeH3Shot(shot: shot, plan: $0, project: project) }
        guard shot.model == .ltx25, let draft, draft.ltxKeyframeMode != .none else {
            showingServerless = true
            return
        }
        guard canRender, session.flushShots() else { return }
        session.perform("Preparing the LTX keys for review…") {
            let take = try await project.freezeTake(
                scene: scene, shot: shot, plan: draft, catalog: store.catalog,
                adapterFolder: session.adapterLibrary.resolve
            )
            preparedKeys = try LTXKeyReview(take: take, sceneID: scene.id, plan: draft, directory: project.directory)
            showingServerless = true
        }
    }

    private func enqueue(
        serverlessToken: String?, retainLatent: Bool = false, publication: RefPackPublishing.Review? = nil,
        prepared: LTXKeyReview? = nil, native: NativeH3Shot? = nil
    ) {
        guard canRender, let draft, session.flushShots() else { return }
        let account = session.gpu.runpodKeyFingerprint
        session.perform("Preparing \(shot.name) for Compute…", gate: serverlessToken == nil ? .edit : .run) {
            do {
                let access: StudioSession.HubRenderAccess?
                if let serverlessToken {
                    try session.requireServerlessAccount(account)
                    if let native, native != NativeH3Shot(shot: shot, plan: draft, project: project) {
                        throw StudioError.message("The shot changed. Review its render quality again.")
                    }
                    let variant = native == nil ? ServerlessRenderRoute(model: shot.model, plan: draft) : .nativeH3
                    access = try await session.preflightHubRender(
                        for: variant,
                        hasPendingRefPacks: !project.refPacksPendingPublication(for: draft.routes).isEmpty,
                        publication: publication, repositories: renderRepos, token: serverlessToken
                    )
                } else {
                    access = nil
                }
                var frozen: TakeRecord
                if let prepared {
                    frozen = try prepared.reviewedTake(shot: shot, scene: scene, plan: draft)
                    if frozen.runName == "" {
                        frozen.runName = await session.takeRunNamer()?.name(for: frozen.request.reviewedPrompt) ?? ""
                    }
                } else {
                    frozen = try await project.freezeTake(
                        scene: scene, shot: shot, plan: draft, catalog: store.catalog,
                        runNamer: session.takeRunNamer(),
                        writePrompts: session.shotPromptWriter(for: draft.recipe(for: shot)),
                        adapterFolder: session.adapterLibrary.resolve
                    )
                }
                if let serverlessToken {
                    try native?.prepare(&frozen)
                    frozen.execution.retainLatent = retainLatent
                    try await session.submitHubRender(
                        frozen, project: project, sceneID: scene.id, repositories: renderRepos, token: serverlessToken,
                        verifiedAccess: access
                    )
                    return
                }
                if let estimate = ShotRenderEstimate.current(
                    takes: takes, plan: draft, shot: shot, scene: scene, project: project,
                    rental: session.compute.rental
                ) {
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
                if shot.model == .ltx25 { session.compute.rental.includeLTX = true }
                session.showRenderQuote = true
                session.workspace = .compute
            } else { session.compute.jobs.ready() }
        }
    }
}

private extension ShotPage {
    var serverlessIssue: String? {
        if shot.model == .h3, draft?.timedGuide != nil { return ShotAnchor.podOnly }
        guard shot.model == .ltx25 else { return nil }
        if let draft, !draft.supportsLTXQueue { return ServerlessRenderRoute.unsupportedLTX }
        return ServerlessRenderRoute.ltxImage == nil ? ServerlessRenderRoute.unavailable : nil
    }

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
}
