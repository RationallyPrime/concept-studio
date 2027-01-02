import ConceptCore
import Foundation
import PrevisCore

/// Only contiguous, ready shots are offered. A skipped shot would change the director's sequence.
struct NativeH3Plan: Equatable {
    let shot: Shot
    let plan: ShotPlan
    let fit: NativeH3Shot

    static func sequence(
        from shot: Shot, draft: ShotPlan, scene: PrevisScene,
        project: ProductionProject, edit: SceneEdit, adapterFolder: (UUID) throws -> URL
    ) -> [Self] {
        var result = [Self]()
        guard let first = scene.shots.firstIndex(of: shot) else { return [] }
        for item in scene.shots[first...] {
            let saved = item == shot ? draft : try? project.plan(sceneID: scene.id, shot: item, scene: scene)
            guard let plan = saved, plan.hasShotText(for: item),
                  let fit = NativeH3Shot(shot: item, plan: plan, project: project) else { break }
            let requirements = project.shotRequirements(
                scene: scene, shot: item, plan: plan, edit: edit, adapterFolder: adapterFolder
            )
            guard requirements.problems.isEmpty else { break }
            result.append(Self(shot: item, plan: plan, fit: fit))
        }
        return result
    }

    func canReroll(_ take: TakeRecord) -> Bool {
        guard let setup = take.setup, take.canReuseSettings, take.completedMovie != nil,
              setup.shot == shot, take.shotID == shot.id, take.execution.retainLatent != true,
              let route = try? take.serverlessVariant, route.isNative else { return false }
        var previous = setup.plan
        previous.fixedSeed = plan.fixedSeed
        return previous == plan
    }
}

struct NativeH3Review {
    let plans: [NativeH3Plan]
    let owner: String
    let reroll: TakeRecord?
    let publication: RefPackPublishing.Review?
    /// The name of a single take, when it is known beforehand.
    var takeID: UUID?
}

extension ProductionProject {
    func nativeReroll(
        _ source: TakeRecord, sceneID: String, plan: ShotPlan, id: UUID = UUID()
    ) throws -> TakeRecord {
        var take = try replay(source, id: id)
        var seed = Int.random(in: 0 ... Int(Int32.max))
        while seed == source.request.seed {
            seed = Int.random(in: 0 ... Int(Int32.max))
        }
        if let setup = source.setup {
            var plan = setup.plan
            plan.fixedSeed = nil
            take.setup = TakeSetup(shot: setup.shot, blocking: setup.blocking, plan: plan, cast: setup.cast)
        }
        take.origin = "render"
        take.runNumber = try plan.runNumber(after: takes(sceneID: sceneID, shotID: source.shotID))
        take.request.seed = seed
        take.request.seedPolicy = .independentRandom
        var draft = H3CockpitGraph.Draft(take.request.graph)
        draft.set("15", "seed", .int(seed))
        if draft.input("71", "base_seed")?.intValue != nil { draft.set("71", "base_seed", .int(seed)) }
        take.request.graph = draft.nodes
        return take
    }
}

extension StudioSession {
    func renderReviewedSequence(
        _ review: NativeH3Review, project: ProductionProject, scene: PrevisScene, store: ShotsStore,
        token: String, repositories: String, account: String,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws {
        try requireServerlessAccount(account)
        guard !review.plans.isEmpty, !store.isReadOnly, store.document.scenes.contains(scene),
              review.reroll == nil || review.plans.count == 1 else { throw CancellationError() }
        let pending = review.plans.contains { !project.refPacksPendingPublication(for: $0.plan.routes).isEmpty }
        let access = try await preflightHubRender(
            for: review.plans.count > 1 || review.reroll != nil ? .h3Renderer : .nativeH3,
            // The prepared input is kept in a private dataset, whatever the shots use.
            hasPendingRefPacks: pending, privateInputs: true, publication: review.publication,
            repositories: repositories, token: token, hubTransport: hubTransport
        )
        let takes = try await prepareNativeTakes(review, project: project, scene: scene, store: store)
        try await submitNativeTakes(
            takes, project: project, sceneID: scene.id, repositories: repositories, token: token,
            access: access, owner: review.owner, hubTransport: hubTransport
        )
    }

    /// Shots don't depend on each other's words, so their prompts are written side by side. The takes come back in
    /// the reviewed order, and nothing is sent unless every shot is ready.
    func prepareNativeTakes(
        _ review: NativeH3Review, project: ProductionProject, scene: PrevisScene, store: ShotsStore
    ) async throws -> [TakeRecord] {
        // Two shots asking at once would find the account still loading, and one would go out without its prompt.
        if [ModelJob.writeShotPrompt, .nameTake].contains(where: { model(for: $0).account == .chatgpt }) {
            await loadShotPromptChatGPTModels()
        }
        let status = message
        defer { message = status }
        return try await withThrowingTaskGroup(of: (Int, TakeRecord).self) { group in
            var waiting = review.plans.enumerated().makeIterator()
            func startNext() {
                guard let (index, item) = waiting.next() else { return }
                group.addTask {
                    try await (index, self.prepareNativeTake(
                        item, id: review.takeID ?? UUID(), reroll: review.reroll, project: project, scene: scene,
                        store: store
                    ))
                }
            }
            for _ in 0 ..< max(concurrency, 1) {
                startNext()
            }
            var takes = [Int: TakeRecord]()
            while let (index, take) = try await group.next() {
                takes[index] = take
                startNext()
            }
            return review.plans.indices.compactMap { takes[$0] }
        }
    }

    private func prepareNativeTake(
        _ item: NativeH3Plan, id: UUID, reroll: TakeRecord?, project: ProductionProject, scene: PrevisScene,
        store: ShotsStore
    ) async throws -> TakeRecord {
        let plan = try project.plan(sceneID: scene.id, shot: item.shot, scene: scene)
        guard plan == item.plan, item.fit == NativeH3Shot(shot: item.shot, plan: plan, project: project) else {
            throw StudioError.message("A shot changed. Review the sequence again.")
        }
        if let reroll {
            guard item.canReroll(reroll) else { throw StudioError.message("Review this take again.") }
            return try project.nativeReroll(reroll, sceneID: scene.id, plan: plan, id: id)
        }
        var take = try await project.freezeTake(
            id: id, scene: scene, shot: item.shot, plan: plan, catalog: store.catalog,
            runNamer: takeRunNamer(film: project),
            writePrompts: shotPromptWriter(
                for: .clip, about: FactPlace(scene: scene.id, shot: item.shot.id),
                in: FilmFacts(project: project, openScene: scene)
            ),
            adapterFolder: adapterLibrary.resolve
        )
        try item.fit.prepare(&take)
        return take
    }
}
