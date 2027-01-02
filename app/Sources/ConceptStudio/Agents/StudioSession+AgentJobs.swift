import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Starts an AI app's paid jobs as if the person had pressed the button: the same checks, the same code, the same
/// defaults. Without a budget it only says what the job would cost and which GPUs could do it.
@MainActor extension StudioSession {
    func startJob(_ work: AgentWork, budget: UUID?, in id: String) async throws -> String {
        try work.requireOnlyItsOwnFields()
        // Another app or Terminal may just have saved something the job should use.
        guard flushShots() else {
            throw StudioError.message(
                "The director has unsaved changes that Studio is asking them about. Nothing was started."
            )
        }
        followFilm()
        let film = try requireOpenFilm(id)
        if let budget {
            try agentBudgets.requireApproved(budget, film: id)
            // The checks below would name the running job's effects, such as a take that waits in Compute.
            try requireFreeForAJob()
        }
        let prepared = switch work.kind {
        case .take: try await takeJob(work, film: film, quoteOnly: budget == nil)
        case .picture: try await pictureJob(work, film: film, quoteOnly: budget == nil)
        case .refpack: try await refPackJob(work, film: film, quoteOnly: budget == nil)
        case .voice: try await voiceJob(work, film: film, quoteOnly: budget == nil)
        case .training: try await trainingJob(work, film: film, quoteOnly: budget == nil)
        }
        guard let budget else {
            return try ProductionInspection.json(AgentQuoteReport(
                job: work.kind, title: prepared.job.title, mostUSD: prepared.job.most.dollars, needs: prepared.needs,
                gpus: prepared.gpus, uploads: prepared.uploads
            ))
        }
        // Checking took a moment, and the person may have opened another film in it.
        _ = try requireOpenFilm(id)
        try begin(prepared, from: budget, film: id)
        return try ProductionInspection.json(AgentStartReport(
            prepared, budget: agentBudgets.all.first { $0.id == budget }
        ))
    }

    /// Nothing waits between the check, the hold and taking the window's one place for running work, so two requests
    /// can't both pass.
    private func begin(_ prepared: PreparedAgentJob, from budget: UUID, film: String) throws {
        try requireFreeForAJob()
        let running = try agentBudgets.start(prepared.job, from: budget, film: film, work: prepared.run)
        perform(prepared.job.title, usesPod: prepared.usesPod) {
            try await withTaskCancellationHandler { try await running.value } onCancel: { running.cancel() }
        }
    }

    private func requireFreeForAJob() throws {
        guard !busy, !editing else {
            throw StudioError.message(
                "ConceptStudio is busy: “\(busy ? runTitle : editTitle)”. It does one job at a time. Nothing was "
                    + "started. Try again when that has ended."
            )
        }
    }

    // MARK: A take

    func takeJob(_ work: AgentWork, film: ProductionProject, quoteOnly: Bool) async throws -> PreparedAgentJob {
        let address = try work.shot()
        guard let saved = film.scenes.first(where: { $0.id == address.scene }) else {
            throw StudioError.message("This film has no such scene.")
        }
        let store = try editor(for: saved, in: film)
        let wanted = try AgentTake(work, address: address, film: film, store: store)
        if let reason = try blockedReason(wanted, film: film, store: store) { throw StudioError.message(reason) }
        _ = try? await huggingFace.loadPublishingProfile()
        let offer = try offer(wanted, film: film, store: store)
        let id = UUID()
        let title = "Take of \(wanted.shot.name) in \(wanted.scene.name)"
        let job = AgentJob(id: id, kind: .render, title: title, most: MostItCanCost(serverless: offer.prices))
        if quoteOnly {
            return await PreparedAgentJob(
                job: job, needs: wanted.needs(offer), gpus: takeGPUs(wanted, offer: offer, film: film),
                uploads: Self.uploads(offer.pending), run: { nil }
            )
        }
        _ = try requireServerlessComputeReady()
        try requireAcceptedLicence(for: offer.variant)
        // Without an answer the take would wait for one. After a no, it renders with the person's own words.
        let writes = rewriteShortShotPrompts || wanted.plan.recipe(for: wanted.shot) == .longTake
        try await requireAnswerAboutLabs(writes ? [.nameTake, .writeShotPrompt] : [.nameTake], film: film)
        let pending = offer.pending
        let token = try await requireAccounts(
            for: offer.accessRoute, operation: offer.operation(pending: pending), privateInputs: offer.privateInputs
        )
        return PreparedAgentJob(
            job: job, result: "scenes/\(address.scene)/shots/\(address.shot)/takes/\(id.uuidString)"
        ) { [self] in
            try await render(wanted, as: id, film: film, store: store, prices: offer.prices, token: token)
            return nil
        }
    }

    private func render(
        _ wanted: AgentTake, as id: UUID, film: ProductionProject, store: ShotsStore,
        prices: [ServerlessPost.Price], token: String
    ) async throws {
        try wanted.save(in: film, store: store)
        if wanted.changesSettings { followFilm() }
        guard let film = production, film.id == wanted.film else { throw CancellationError() }
        let current = try AgentTake(.init(kind: .take), address: wanted.address, film: film, store: store)
        var offer = try offer(current, film: film, store: store)
        guard offer.prices == prices else {
            throw StudioError.message("The shot changed while this take was being prepared. Nothing was sent.")
        }
        offer.keys = try await ltxReview(
            current.shot, plan: current.plan, scene: current.scene, store: store, project: film, id: id
        )
        offer.publication = offer.review(of: offer.pending)
        try await render(
            offer, shot: current.shot, scene: current.scene, store: store, token: token, id: id,
            hubTransport: filmAccounts.web
        )
    }

    /// The render sheet names these files to the person. An AI app's job has no sheet.
    private static func uploads(_ pending: [RefPackPublishing.Upload]) -> String? {
        let names = pending.flatMap(\.files).map { ($0.path as NSString).lastPathComponent }
        return names.isEmpty ? nil : "RefPack files that exist only on this Mac go to the director’s private Hugging "
            + "Face dataset first: \(names.joined(separator: ", "))."
    }

    private func offer(_ take: AgentTake, film: ProductionProject, store: ShotsStore) throws -> RenderOffer {
        try renderOffer(
            take.shot, plan: take.plan, scene: take.scene, project: film, edit: film.edit(for: take.scene.id),
            priorTakes: [], repositories: preferences.string(forKey: RenderOffer.repositoriesKey) ?? ""
        )
    }

    private func blockedReason(_ take: AgentTake, film: ProductionProject, store: ShotsStore) throws -> String? {
        let requirements = try film.shotRequirements(
            scene: take.scene, shot: take.shot, plan: take.plan, edit: film.edit(for: take.scene.id),
            adapterFolder: adapterLibrary.resolve
        )
        let issue = ServerlessRenderRoute.issue(for: take.shot, plan: take.plan)
        return renderBlockedReason(
            take.shot, plan: take.plan, sceneID: take.scene.id, project: film, readOnly: store.isReadOnly,
            issues: requirements.problems + [issue].compactMap(\.self)
        )
    }

    // MARK: Pictures

    func pictureJob(_ work: AgentWork, film: ProductionProject, quoteOnly: Bool) async throws -> PreparedAgentJob {
        let route = ServerlessRenderRoute.h3Image
        let draft = try StillDraft(work, film: film)
        let price = route.price(account: gpu.runpodKeyFingerprint)
        let title = draft.count == 1 ? "A picture" : "\(draft.count) pictures"
        func job(_ id: UUID) -> AgentJob {
            AgentJob(id: id, kind: .pictures, title: title, most: MostItCanCost(serverless: [price]))
        }
        if quoteOnly {
            let card = await serverlessGPU(
                route, seconds: nil, note: JobGPU.unmeasured, cannot: nil, most: price.maximumExecutionCost
            )
            return PreparedAgentJob(
                job: job(UUID()), needs: "\(draft.width) × \(draft.height) pictures from H3 Image, in one job.",
                gpus: [card], uploads: Self.uploads(film.refPacksPendingPublication(for: draft.routes)), run: { nil }
            )
        }
        _ = try requireServerlessComputeReady()
        guard !compute.rental.mayBeBilling else {
            throw StudioError.message("The director has to stop the render GPU in Compute before pictures can be made.")
        }
        try requireAcceptedLicence(for: route)
        let batch = try await Task.detached(priority: .userInitiated) {
            try draft.freeze(in: film, quote: nil, serverless: true)
        }.value
        let pending = film.refPacksPendingPublication(for: batch.routes, matching: batch.requiredRefPackDigests)
        let token = try await requireAccounts(
            for: route, operation: .take(
                publish: !pending.isEmpty, long: false, privateInputs: !batch.requiredHubDigests.isEmpty
            ), privateInputs: !batch.requiredHubDigests.isEmpty
        )
        let publication = pending.isEmpty ? nil : connectedPublisher.map {
            RefPackPublishing.Review(owner: $0, files: pending.flatMap(\.files))
        }
        return PreparedAgentJob(job: job(batch.id)) { [self] in
            try await submitServerlessStills(
                batch, in: film, token: token, hubTransport: filmAccounts.web, publication: publication
            )
            return nil
        }
    }
}

extension ServerlessRenderRoute {
    /// A job of the usual length on this worker.
    func price(account: String) -> ServerlessPost.Price {
        .init(hourlyRate: maximumRate, seconds: timeout, account: account)
    }
}

/// The shot an AI app wants a take of, with the settings it named. Nothing changes in the film until `save`.
@MainActor struct AgentTake {
    let film: UUID
    let address: (scene: String, shot: String)
    let scene: PrevisScene
    let shot: Shot
    let plan: ShotPlan
    private let before: (shot: Shot, plan: ShotPlan)
    private let frame: ShotFrameChoice?

    var changesSettings: Bool {
        plan != before.plan || shot != before.shot
    }

    init(_ work: AgentWork, address: (scene: String, shot: String), film: ProductionProject, store: ShotsStore) throws {
        guard let scene = store.document.scenes.first(where: { $0.id == address.scene }),
              let saved = scene.shots.first(where: { $0.id == address.shot }) else {
            throw StudioError.message("This scene has no such shot.")
        }
        let original = try film.plan(sceneID: scene.id, shot: saved, scene: scene)
        var shot = saved, plan = original, frame: ShotFrameChoice?
        if work.speed != nil || work.gpu != nil || work.megapixels != nil, saved.model != .h3 || original.usesSolar {
            throw StudioError.message("Speed, size and GPU can be chosen for MiniMax H3 shots. Leave them out here.")
        }
        if let speed = work.speed {
            let choices = ShotPlan.speeds
            guard choices.contains(speed) else {
                throw StudioError.message("Choose one of Setup’s speeds: \(choices.joined(separator: ", ")).")
            }
            plan.controls[ShotPlan.speed.fieldID] = .string(speed)
        }
        if let megapixels = work.megapixels {
            let choice = try ShotFrame(shot: saved, plan: plan).edited(megapixels: megapixels)
            plan.applyFrame(choice)
            shot.canvas = choice.canvas
            frame = choice
        }
        if let gpu = work.gpu {
            let card = try H3Card(named: gpu)
            plan.serverlessQuality = card == .pro6000 ? .maximum : .automatic
            if card == .rtx5090, let reason = NativeH3Shot.largerCardReason(shot: shot, plan: plan, project: film) {
                throw StudioError.message(reason)
            }
        }
        (self.film, self.address, self.scene) = (film.id, address, scene)
        (self.shot, self.plan, self.frame) = (shot, plan, frame)
        before = (saved, original)
    }

    /// Saves the named settings on the shot, as Setup does, in one step of the film's Undo.
    func save(in project: ProductionProject, store: ShotsStore) throws {
        guard changesSettings else { return }
        func save(_ plan: ShotPlan) throws {
            _ = try project.savePlan(plan, replacing: before.plan, for: before.shot, in: scene, by: .agent)
        }
        guard let frame else { return try save(plan) }
        // The size is the scene's and the rest is the plan's. One step holds both, in the app's name.
        try store.flush()
        let change = FilmChange(
            name: "Change shot setup", author: .agent,
            place: project.place(scene.id, shot: shot.id)
        )
        do {
            try project.history.save(change) { _ in
                var edited = plan
                try edited.setFrame(for: before.shot, to: frame, in: store, persist: save)
            }
        } catch {
            store.reload()
            throw error
        }
    }

    func needs(_ offer: RenderOffer) -> String {
        let size = (try? ShotFrame(shot: shot, plan: plan).resolution()) ?? shot.canvas
        let seconds = (Double(shot.frameCount) / 24).formatted(.number.precision(.fractionLength(0 ... 1)))
        let work = "\(seconds) seconds at \(size.width) × \(size.height)"
        guard let peak = offer.native?.load.peak else {
            return work + "."
        }
        return work + ", about \(peak.formatted(.number.precision(.fractionLength(1)))) GiB of GPU memory on the "
            + "RTX 5090’s compressed model."
    }
}

@MainActor
extension StillDraft {
    /// The picture an AI app describes, as Create Picture sets one up: each of the cast from its newest RefPack.
    init(_ work: AgentWork, film: ProductionProject) throws {
        guard let words = work.prompt, !words.isBlank else {
            throw StudioError.message("Describe the picture as “prompt”.")
        }
        var shape = film.defaultShape
        if let named = work.shape {
            guard let choice = ShotAspect.choices.first(where: { $0.rawValue == named }) else {
                throw StudioError.message(
                    "Choose one of these shapes: \(ShotAspect.choices.map(\.rawValue).joined(separator: ", "))."
                )
            }
            shape = choice
        }
        let cast = try (work.cast ?? []).map { address in
            let id = try AgentWork.worldItem(address)
            guard let asset = film.assets.first(where: { $0.id == id }) else {
                throw StudioError.message("Cast & World has nothing at \(address).")
            }
            return asset
        }
        var plan = try ShotPlan(routes: cast.map { asset in
            guard let build = film.refPackBuilds(slug: asset.slug).first else {
                throw StudioError.message("\(asset.title) has no RefPack yet. Build one first, or leave it out.")
            }
            return ShotRoute(slug: asset.slug, buildID: build.buildDirectory.lastPathComponent)
        })
        let people = cast.filter { $0.role == .character }
        if people.count == 1, let person = people.first, let outfit = cast.first(where: { $0.role == .outfit }) {
            plan.assignOutfit(outfit.slug, to: person.slug, assets: film.assets)
        }
        self.init(shape: shape)
        (prompt, routes, count) = (words, plan.routes, work.count ?? count)
    }
}
