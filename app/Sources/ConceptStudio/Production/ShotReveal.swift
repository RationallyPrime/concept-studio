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

    /// Measure the same set occlusion and camera clipping as the editor, one real frame at a time.
    private static func reveal(
        _ scene: PrevisScene, shot: Shot, actorID: EntityID, catalog: ContentCatalog
    ) async throws -> Int? {
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: catalog)
        for index in 0 ..< shot.frameCount {
            try Task.checkCancellation()
            let cast = StagingAnalysis.characters(in: evaluator.frame(index))
            if cast.contains(where: { $0.entityID == actorID && $0.isVisible }) { return index }
        }
        return nil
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
                if setups.count == 4 {
                    return Self(
                        name: actor.name, actorID: actorID, original: original,
                        alternatives: setups.sorted { $0.frame < $1.frame },
                        edit: edit, plan: plan, seed: plan.fixedSeed ?? Int.random(in: 0 ... Int(Int32.max))
                    )
                }
            }
        }
        throw StudioError.message(
            "Only \(setups.count) changes were visible. Give the entrance or camera move more time in Blockout."
        )
    }

    func requireCurrent(in project: ProductionProject) throws {
        let scene = original.scene, shot = original.shot
        try project.requireWritableScene(scene.id)
        let saved = try ShotsDocumentFile.load(from: project.shotsURL(for: scene.id), recoverUnreadable: false)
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
        if plan.writtenShot == nil, let prompt = original.shot.prompt, prompt.sceneRevision != original.scene.revision {
            throw StudioError.message("Update the shot prompt in Blockout for the current scene before rendering.")
        }
        let history = try project.takes(sceneID: original.scene.id, shotID: original.shot.id)
        var results = [TakeRecord]()
        var writer = session.shotPromptWriter(for: plan.recipe(for: original.shot))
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
                let prompts = take.request.beats.map(\.text)
                writer = { _ in prompts }
            } else { writer = nil }
            results.append(take)
        }
        try requireCurrent(in: project)
        return results
    }
}

@MainActor
extension ShotReveal {
    func queue(
        selected: Set<Int>, session: StudioSession, project: ProductionProject, catalog: ContentCatalog,
        quote: ProductionOperationQuote, estimate: ShotRenderEstimate?, transport: URLSession = .shared
    ) async throws {
        guard !session.demoMode, ProductionOperationQuote(rental: session.compute.rental) == quote else {
            throw StudioError.message("Review the current GPU, price and ceiling in Compute.")
        }
        var takes = try await freeze(selected: selected, project: project, catalog: catalog, session: session)
        if let estimate {
            for index in takes.indices {
                takes[index].cost.quotedJobUSD = estimate.dollars
                takes[index].cost.quoteBasis = estimate.description
            }
        }
        try await session.queueOperations(
            takes, sceneID: original.scene.id, in: project, quote: quote, transport: transport
        ) { try requireCurrent(in: project) }
    }
}
