import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// The four measured alternatives travel with either selected take. Frame numbers are shot-local.
struct RevealChoice: Codable, Equatable {
    let actorID: EntityID
    let original: Int
    let alternatives: [Int]
    let selected: Int
}

struct ShotReveal {
    static let needsH3 = "Reveal takes use H3 pose guidance. Choose MiniMax H3 in Setup."

    struct Setup: Identifiable {
        let scene: PrevisScene
        let shot: Shot
        let frame: Int
        let change: String
        var id: Int {
            frame
        }
    }

    let name: String
    let actorID: EntityID
    let original: Setup
    let alternatives: [Setup]
    let edit: SceneEdit
    let plan: ShotPlan
    let seed: Int

    private static func reveal(
        _ scene: PrevisScene, shot: Shot, actorID: EntityID, catalog: ContentCatalog
    ) async throws -> Int? {
        try ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog).firstPoseFrame(of: actorID)
    }

    /// A walk can end with a stand at the same spot a fraction of a second later.
    /// Borrow only from a final hold. A later mark can cut an intermediate hold short.
    private static func delayEntrance(
        _ marks: [ActorMark], arrival index: Int, by delay: Double, end: Double
    ) -> [ActorMark]? {
        guard delay > 0, index + 2 == marks.count else { return nil }
        var start = marks[index - 1], arrival = marks[index], stop = marks[index + 1]
        guard arrival.position == stop.position, stop.via.isEmpty, stop.gait == .stand,
              stop.hold >= delay, stop.time + delay < end else { return nil }
        start.hold += delay
        arrival.time += delay
        stop.time += delay
        stop.hold -= delay
        return [stop, arrival, start]
    }

    @MainActor static func rehearse(
        scene: PrevisScene, shot: Shot, actorID: EntityID, catalog: ContentCatalog, edit: SceneEdit, plan: ShotPlan
    ) async throws -> Self {
        guard shot.model == .h3 else { throw StudioError.message(needsH3) }
        guard let actor = scene.entities.first(where: { $0.id == actorID }), scene.shots.contains(shot),
              let frame = try await reveal(scene, shot: shot, actorID: actorID, catalog: catalog), frame > 0 else {
            throw StudioError
                .message("Choose someone who enters the frame after the opening. Check the camera in Blockout.")
        }
        let original = Setup(scene: scene, shot: shot, frame: frame, change: "Original")
        let document = ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene])
        let copy = ShotsStore(catalog: catalog, document: document, saveURL: nil)
        copy.currentShotID = shot.id
        try copy.perform(.giveOwnBlocking(shot.id, takeID: PrevisIDs.make("take")))
        guard let local = copy.currentScene, let localShot = copy.currentShot else {
            throw ShotsEditingError.missing("shot")
        }
        let marks = local.blocking.first { $0.id == localShot.blockingTakeID }?.tracks
            .first { $0.entityID == actorID }?.marks ?? []
        let time = FrameGrid.time(ofFrame: frame)
        var setups = [Setup]()
        var seen = Set([frame])
        func result() -> Self {
            Self(
                name: actor.name, actorID: actorID, original: original,
                alternatives: setups.sorted { $0.frame < $1.frame },
                edit: edit, plan: plan, seed: plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max))
            )
        }
        // Prefer the entrance mark. If a camera move reveals a stationary actor, retime that move instead.
        let half = FrameGrid.fps / 2
        let steps = [half, 2 * half, 3 * half, 4 * half, half / 2, half / 4, 5 * half, 6 * half]
        for camera in [false, true] {
            let times = camera ? shot.camera.marks.map(\.time) : marks.map(\.time)
            guard let index = times.firstIndex(where: { $0 >= time }), index > 0 else { continue }
            let before = times[index - 1] + (camera ? shot.camera.marks[index - 1].hold : marks[index - 1].hold)
            let end = FrameGrid.time(ofFrame: shot.frameCount)
            let after = index + 1 < times.count ? times[index + 1] : end
            let hold = camera ? shot.camera.marks[index].hold : marks[index].hold
            for offset in steps.flatMap({ [-$0, $0] }) {
                let delay = Double(offset) / Double(FrameGrid.fps)
                let arrival = times[index] + delay
                guard arrival > before, arrival < end else { continue }
                let trial = ShotsStore(catalog: catalog, document: copy.document, saveURL: nil)
                if !camera, let entrance = delayEntrance(marks, arrival: index, by: delay, end: end) {
                    try trial.perform(entrance.map { .updateActorMark(shot.id, actorID, $0) })
                } else {
                    guard index + 1 == times.count || arrival + hold < after else { continue }
                    if camera {
                        var mark = shot.camera.marks[index]
                        mark.time = arrival
                        try trial.perform(.updateCameraMark(shot.id, mark))
                    } else {
                        var mark = marks[index]
                        mark.time = arrival
                        try trial.perform(.updateActorMark(shot.id, actorID, mark))
                    }
                }
                guard let changed = trial.currentScene, let take = changed.shots.first(where: { $0.id == shot.id }),
                      let first = try await reveal(changed, shot: take, actorID: actorID, catalog: catalog),
                      seen.insert(first).inserted else { continue }
                let title = camera ? "Camera" : actor.name
                let change = "\(title) mark \(index + 1) · \(abs(offset)) frames \(offset < 0 ? "earlier" : "later")"
                setups.append(Setup(scene: changed, shot: take, frame: first, change: change))
                if setups.count == 4 { return result() }
            }
        }
        if setups.count >= 2 { return result() }
        throw StudioError.message(
            "Studio found \(setups.count) visible changes and needs two to compare. "
                + "Give the entrance or camera move more time in Blockout."
        )
    }

    func requireCurrent(in project: ProductionProject) throws {
        let scene = original.scene, shot = original.shot
        try project.requireWritableScene(scene.id)
        let saved = try ShotsDocumentFile.load(
            from: FilmFile.blockout(scene.id).url(in: project.directory), recoverUnreadable: false
        )
        guard !saved.readOnly, saved.document.scenes.contains(scene),
              try project.edit(for: scene.id) == edit,
              try project.plan(sceneID: scene.id, shot: shot, scene: scene) == plan else {
            throw StudioError.message("The setup changed. Rehearse again before approving a pair.")
        }
    }

    var renderPlan: ShotPlan {
        var copy = plan
        // The temporary marks bump the trial scene's revision. Freeze the validated original words for both.
        copy.writtenShot = plan.shotText(for: original.shot)
        copy.fixedSeed = seed
        // The entrance is measured on the first visible pose pixel.
        copy.fullScene = nil
        copy.blockingGuide = .pose
        copy.branches.insert(.controlVideo)
        return copy
    }

    @MainActor func freeze(
        selected: Set<Int>, project: ProductionProject, catalog: ContentCatalog, session: StudioSession
    ) async throws -> [TakeRecord] {
        guard original.shot.model == .h3 else { throw StudioError.message(Self.needsH3) }
        let pair = alternatives.filter { selected.contains($0.frame) }
        guard pair.count == 2, selected.count == 2 else {
            throw StudioError.message("Choose exactly two rehearsed reveals.")
        }
        try requireCurrent(in: project)
        guard plan.hasValidDuration(for: original.shot) else { throw StudioError.message(ShotPlan.durationError) }
        let history = try project.takes(sceneID: original.scene.id, shotID: original.shot.id)
        var results = [TakeRecord]()
        var writer = session.shotPromptWriter(
            for: plan.recipe(for: original.shot),
            about: FactPlace(scene: original.scene.id, shot: original.shot.id),
            in: FilmFacts(project: project, openScene: original.scene)
        )
        for setup in pair {
            var draft = renderPlan
            draft.runName = "\(name) · reveal at frame \(setup.frame)"
            var take = try await project.freezeTake(
                scene: setup.scene, shot: setup.shot, plan: draft, catalog: catalog,
                writePrompts: writer,
                adapterFolder: session.adapterLibrary.resolve
            )
            take.reveal = RevealChoice(
                actorID: actorID, original: original.frame, alternatives: alternatives.map(\.frame),
                selected: setup.frame
            )
            take.runNumber = draft.runNumber(after: history + results)
            // Keep both performances on the exact same words, including windowed prompt rewrites.
            if take.request.promptRewriteFailed == false {
                let written = ShotPromptWriter.Written(
                    prompts: take.request.beats.map(\.text), sections: take.request.referenceSections
                )
                writer = { _ in written }
            } else { writer = nil }
            results.append(take)
        }
        try requireCurrent(in: project)
        return results
    }
}

@MainActor
extension ShotReveal {
    struct Review {
        let selected: Set<Int>
        let route: ServerlessRenderRoute
        let price: ServerlessPost.Price
    }

    func review(selected: Set<Int>, session: StudioSession, project: ProductionProject) async throws -> Review {
        try requireCurrent(in: project)
        guard selected.count == 2, selected.isSubset(of: alternatives.map(\.frame)) else {
            throw StudioError.message("Choose exactly two rehearsed reveals.")
        }
        let provider = try session.requireServerlessComputeReady()
        let account = session.gpu.runpodKeyFingerprint
        let route = ServerlessRenderRoute.h3(renderPlan.h3Variant)
        let client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        let rate = try await client.renderRate()
        try session.requireServerlessAccount(account)
        return Review(
            selected: selected, route: route,
            price: .init(
                hourlyRate: rate,
                seconds: H3VideoVariant.renderLimit(for: original.shot, plan: renderPlan),
                account: account
            )
        )
    }

    /// Validate both pose movies and payloads before purchasing either take. Only a verified
    /// first delivery can advance the pair. Recovery collects the submitted job alone.
    func queue(
        _ review: Review, session: StudioSession, project: ProductionProject, catalog: ContentCatalog,
        token: String, repositories: String, publication: RefPackPublishing.Review?,
        hubTransport: any HTTPTransport = URLSessionTransport(timeout: 30)
    ) async throws {
        let route = review.route, price = review.price
        let sceneID = original.scene.id
        func check() throws {
            try Task.checkCancellation()
            guard !session.compute.stoppingAll, !session.compute.leaveServerlessRendering,
                  !session.demoMode else { throw CancellationError() }
            try session.requireServerlessAccount(price.account)
            try requireCurrent(in: project)
        }
        try check()
        let provider = try session.requireServerlessComputeReady()
        var client = RunPodServerless(key: provider.key, transport: provider.transport, render: route)
        client.jobLimit = price.seconds
        func checkPrice() async throws {
            guard route == .h3(renderPlan.h3Variant), price.seconds == H3VideoVariant.renderLimit(
                      for: original.shot,
                      plan: renderPlan
                  ),
                  try await client.renderRate() == price.hourlyRate else {
                throw StudioError.message("The render price or worker changed. Review both takes again.")
            }
            try check()
        }
        try await checkPrice()
        let readToken = token.trimmingCharacters(in: .whitespacesAndNewlines)
        let access = try await session.preflightHubRender(
            for: route, hasPendingRefPacks: !project.refPacksPendingPublication(for: renderPlan.routes).isEmpty,
            privateInputs: !renderPlan.routes.isEmpty, publication: publication,
            repositories: repositories, token: readToken, hubTransport: hubTransport
        )
        try check()
        let takes = try await freeze(selected: review.selected, project: project, catalog: catalog, session: session)
        client.readsHub = !access.token.isEmpty
        let hub = RenderHub(token: access.token, transport: hubTransport)
        var prepared = [(TakeRecord, JSONObject)]()
        for var take in takes {
            try check()
            guard try take.serverlessVariant == route else {
                throw StudioError.message("The H3 model changed. Review both takes again.")
            }
            try H3CockpitGraph.checkStockSampling(in: take.request.graph)
            take.cost.serverlessQuote = price
            take.cost.approvedHourlyRate = price.hourlyRate
            let payload = try await session.serverlessPayload(
                for: &take, project: project, sceneID: sceneID, hub: hub, repositories: repositories,
                post: nil, access: access, rate: price.hourlyRate
            )
            _ = try client.submission(payload)
            prepared.append((take, payload))
        }
        try check()
        try await session.storeRenderToken(access.token, provider: provider)
        try check()
        let gpu = session.gpu
        let endpoint = try await gpu.readyQueue(client, key: gpu.renderEndpointKey(route), image: route.image())
        defer { gpu.releaseQueue(endpoint) }
        try check()
        let jobs = session.compute.jobs
        defer { jobs.nativeStops.subtract(takes.map(\.id)) }
        var previous: UUID?
        for (original, payload) in prepared {
            try check()
            try await client.verifyRenderEndpoint(endpoint, route: route)
            try await checkPrice()
            _ = try session.requireServerlessComputeReady()
            if let previous { try jobs.requireDelivered(previous) }
            var take = original
            take.execution.renderEndpoint = endpoint
            take.execution.server = endpoint.queueURL
            take.execution.modelRevisions = [route.repo: route.revision]
            take.execution.imageDigest = endpoint.image.components(separatedBy: "@").last
            let submitted = try await session.startHubJob(
                take, project: project, sceneID: sceneID, runpod: client, endpoint: endpoint, payload: payload
            )
            try await session.followHubRender(submitted, project: project, sceneID: sceneID)
            try jobs.requireDelivered(take.id)
            previous = take.id
        }
    }
}
