import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// What Render… sends and the most it can cost. The person reads it in the render review, and an AI app's take is
/// held against its budget at the same price.
@MainActor struct RenderOffer {
    /// Where the Hub repos typed in the render review are kept.
    nonisolated static let repositoriesKey = "ConceptStudio.renderHubRepositories"
    let project: ProductionProject
    let draft: ShotPlan?
    var model = ShotRenderModel.h3
    /// The RunPod account that pays.
    let account: String
    /// The Hugging Face account that prepared prompts and local RefPacks go to, when one is signed in.
    var publisher: String?
    /// Hub model repos the worker may find this shot's files in.
    var repositories = ""
    var keys: LTXKeyReview?
    /// The shot on the RTX 5090, when it fits.
    var native: NativeH3Shot?
    /// This shot and the ones after it that can follow in one go.
    var sequence: [NativeH3Plan] = []
    var priorTakes: [TakeRecord] = []
    /// How long this shot may run on the RTX PRO 6000.
    var renderLimit: TimeInterval?
    var longTake = false
    /// Zero rerolls the last take. Higher numbers render that many shots.
    var count = 1
    var retainLatent = false

    /// Set when prepared prompts are kept on Hugging Face, which sequences and rerolls need.
    var cacheOwner: String? {
        variant == .nativeH3 && !sequence.isEmpty ? publisher : nil
    }

    var previous: TakeRecord? {
        guard let first = sequence.first, let last = priorTakes.last, first.canReroll(last) else { return nil }
        return last
    }

    var selected: [NativeH3Plan] {
        cacheOwner == nil ? [] : Array(sequence.prefix(max(1, count)))
    }

    var variant: ServerlessRenderRoute {
        if native != nil, !retainLatent { return .nativeH3 }
        return ServerlessRenderRoute(model: model, plan: draft)
    }

    /// The model the worker reads. A sequence or a reroll starts from a prepared prompt.
    var accessRoute: ServerlessRenderRoute {
        cacheOwner != nil && count != 1 ? .h3Renderer : variant
    }

    /// RefPacks and adapters come from Hugging Face, and a sequence keeps its prepared input there.
    var privateInputs: Bool {
        draft?.routes.isEmpty == false || selected.contains { !$0.plan.routes.isEmpty } || accessRoute == .h3Renderer
    }

    /// The upload that was shown. Files that appear later are not part of it.
    var publication: RefPackPublishing.Review?

    /// RefPacks that exist only on this Mac, so they upload first.
    var pending: [RefPackPublishing.Upload] {
        let plans = selected.isEmpty ? [draft].compactMap(\.self) : selected.map(\.plan)
        return plans.flatMap { project.refPacksPendingPublication(for: $0.routes) }
    }

    func review(of pending: [RefPackPublishing.Upload]) -> RefPackPublishing.Review? {
        pending.isEmpty ? nil : publisher.map { .init(owner: $0, files: pending.flatMap(\.files)) }
    }

    func operation(pending: [RefPackPublishing.Upload]) -> FilmSetup.Operation {
        .take(
            publish: FilmSetup.needsPublisher(localPacks: !pending.isEmpty, repositories: repositories),
            long: longTake, privateInputs: privateInputs
        )
    }

    /// When this render stops. A sequence states its longest shot.
    var timeLimit: TimeInterval {
        switch variant {
        case .ref2va, .fl2va: renderLimit ?? variant.timeout
        case .nativeH3: (selected.map(\.fit) + [native].compactMap(\.self)).map(\.limit).max() ?? variant.timeout
        default: variant.timeout
        }
    }

    /// The price of the longest render in this offer.
    var price: ServerlessPost.Price {
        .init(hourlyRate: variant.maximumRate, seconds: timeLimit, account: account)
    }

    /// Every job RunPod is sent. Each shot of a sequence is prepared on one GPU and rendered on another.
    var prices: [ServerlessPost.Price] {
        guard selected.count > 1 else { return [price] }
        let encoder = ServerlessRenderRoute.h3Encoder
        return selected.flatMap { shot in
            [
                .init(hourlyRate: encoder.maximumRate, seconds: encoder.timeout, account: account),
                .init(hourlyRate: variant.maximumRate, seconds: shot.fit.limit, account: account),
            ]
        }
    }
}

extension ShotPlan {
    /// An LTX take with frames or trained adapters is frozen first, so that what is reviewed is what is sent.
    var freezesBeforeReview: Bool {
        ltxKeyframeMode != .none || routes.contains { $0.method == .adapter && $0.importedAdapterID == nil }
    }
}

extension ServerlessRenderRoute {
    /// Why this version of Studio has no worker for the shot.
    static func issue(for shot: Shot, plan: ShotPlan?) -> String? {
        guard shot.model == .ltx25 else { return nil }
        if let plan, !plan.supportsLTXQueue { return unsupportedLTX }
        return ltxImage == nil ? unavailable : nil
    }
}

extension StudioSession {
    /// The Hugging Face account Studio can publish to now.
    var connectedPublisher: String? {
        huggingFace.isConnected ? huggingFace.username : nil
    }

    /// The offer for one shot as it is saved, before anyone chooses a sequence or a kept latent.
    func renderOffer(
        _ shot: Shot, plan: ShotPlan, scene: PrevisScene, project: ProductionProject, edit: SceneEdit,
        priorTakes: [TakeRecord], repositories: String
    ) -> RenderOffer {
        let native = NativeH3Shot(shot: shot, plan: plan, project: project)
        return RenderOffer(
            project: project, draft: plan, model: shot.model, account: gpu.runpodKeyFingerprint,
            publisher: connectedPublisher, repositories: repositories, native: native,
            sequence: native == nil ? [] : NativeH3Plan.sequence(
                from: shot, draft: plan, scene: scene, project: project, edit: edit,
                adapterFolder: adapterLibrary.resolve
            ),
            priorTakes: priorTakes, renderLimit: H3VideoVariant.renderLimit(for: shot, plan: plan),
            longTake: plan.recipe(for: shot) == .longTake
        )
    }

    /// Nil when the shot has nothing to freeze before the review.
    func ltxReview(
        _ shot: Shot, plan: ShotPlan, scene: PrevisScene, store: ShotsStore, project: ProductionProject,
        id: UUID = UUID()
    ) async throws -> LTXKeyReview? {
        guard shot.model == .ltx25, plan.freezesBeforeReview else { return nil }
        let take = try await project.freezeTake(
            id: id, scene: scene, shot: shot, plan: plan, catalog: store.catalog,
            adapterFolder: adapterLibrary.resolve
        )
        return try LTXKeyReview(take: take, sceneID: scene.id, plan: plan, directory: project.directory)
    }

    /// Why Render can't send a shot, in the order the person can do something about it.
    func renderBlockedReason(
        _ shot: Shot, plan: ShotPlan?, sceneID: SceneID, project: ProductionProject, readOnly: Bool, issues: [String]
    ) -> String? {
        if readOnly { return "This scene is read-only." }
        if editing { return "Wait for the current action to finish." }
        if plan?.hasShotText(for: shot) != true {
            return ShotPlan.emptyShotMessage + " Write the shot on Setup first."
        }
        if !demoMode, compute.jobs.hasUncollectedRetainedTake(
            in: project.directory, sceneID: sceneID, shotID: shot.id
        ) {
            return "Collect this shot’s finished take in Compute before rendering another."
        }
        guard let issue = issues.first else { return nil }
        return issues.count == 1 ? issue : "\(issues.count) shot issues to fix first. " + issue
    }

    /// Sends what was offered, and returns when the take has arrived or failed. Render… and an AI app's take both
    /// come here. `id` is the take's name when it is known beforehand.
    func render(
        _ offer: RenderOffer, shot: Shot, scene: PrevisScene, store: ShotsStore, token: String,
        id: UUID = UUID(), hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws {
        let project = offer.project
        if let owner = offer.cacheOwner {
            let review = NativeH3Review(
                plans: offer.selected, owner: owner, reroll: offer.count == 0 ? offer.previous : nil,
                publication: offer.publication, takeID: offer.selected.count == 1 ? id : nil
            )
            return try await renderReviewedSequence(
                review, project: project, scene: scene, store: store, token: token,
                repositories: offer.repositories, account: offer.account, hubTransport: hubTransport
            )
        }
        guard let plan = offer.draft else { throw CancellationError() }
        try requireServerlessAccount(offer.account)
        let native = offer.retainLatent ? nil : offer.native
        if let native, native != NativeH3Shot(shot: shot, plan: plan, project: project) {
            throw StudioError.message("The shot changed. Review its render quality again.")
        }
        let access = try await preflightHubRender(
            for: offer.variant, hasPendingRefPacks: !project.refPacksPendingPublication(for: plan.routes).isEmpty,
            privateInputs: !plan.routes.isEmpty, publication: offer.publication, repositories: offer.repositories,
            token: token, hubTransport: hubTransport
        )
        var take: TakeRecord
        if let keys = offer.keys {
            take = try keys.reviewedTake(shot: shot, scene: scene, plan: plan)
            if take.runName == "" {
                take.runName = await takeRunNamer(film: project)?.name(for: take.request.reviewedPrompt) ?? ""
            }
        } else {
            take = try await project.freezeTake(
                id: id, scene: scene, shot: shot, plan: plan, catalog: store.catalog,
                runNamer: takeRunNamer(film: project),
                writePrompts: shotPromptWriter(
                    for: plan.recipe(for: shot), about: FactPlace(scene: scene.id, shot: shot.id),
                    in: FilmFacts(project: project, openScene: scene)
                ),
                adapterFolder: adapterLibrary.resolve
            )
        }
        try native?.prepare(&take)
        take.execution.retainLatent = offer.retainLatent
        try await submitHubRender(
            take, project: project, sceneID: scene.id, repositories: offer.repositories, token: token,
            hubTransport: hubTransport, verifiedAccess: access
        )
    }
}
