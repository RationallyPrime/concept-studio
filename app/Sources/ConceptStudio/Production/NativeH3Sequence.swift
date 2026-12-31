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
}

extension ProductionProject {
    func nativeReroll(_ source: TakeRecord, sceneID: String, plan: ShotPlan) throws -> TakeRecord {
        var take = try replay(source)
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
        token: String, repositories: String, account: String
    ) async throws {
        try requireServerlessAccount(account)
        guard !review.plans.isEmpty, !store.isReadOnly, store.document.scenes.contains(scene),
              review.reroll == nil || review.plans.count == 1 else { throw CancellationError() }
        let pending = review.plans.contains { !project.refPacksPendingPublication(for: $0.plan.routes).isEmpty }
        let access = try await preflightHubRender(
            for: review.plans.count > 1 || review.reroll != nil ? .h3Renderer : .nativeH3,
            // The prepared input is kept in a private dataset, whatever the shots use.
            hasPendingRefPacks: pending, privateInputs: true, publication: review.publication,
            repositories: repositories, token: token
        )
        var takes = [TakeRecord]()
        for item in review.plans {
            let plan = try project.plan(sceneID: scene.id, shot: item.shot, scene: scene)
            guard plan == item.plan, item.fit == NativeH3Shot(shot: item.shot, plan: plan, project: project) else {
                throw StudioError.message("A shot changed. Review the sequence again.")
            }
            if let source = review.reroll {
                guard item.canReroll(source) else { throw StudioError.message("Review this take again.") }
                try takes.append(project.nativeReroll(source, sceneID: scene.id, plan: plan))
            } else {
                var take = try await project.freezeTake(
                    scene: scene, shot: item.shot, plan: plan, catalog: store.catalog,
                    runNamer: takeRunNamer(), writePrompts: shotPromptWriter(for: .clip),
                    adapterFolder: adapterLibrary.resolve
                )
                try item.fit.prepare(&take)
                takes.append(take)
            }
        }
        try await submitNativeTakes(
            takes, project: project, sceneID: scene.id, repositories: repositories, token: token,
            access: access, owner: review.owner
        )
    }
}
