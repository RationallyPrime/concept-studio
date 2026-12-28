import ConceptCore
import Foundation
import PrevisCore

/// The shot, staging and plan behind a take, kept as they were when it was frozen.
struct TakeSetup: Codable, Equatable {
    let shot: Shot
    let blocking: BlockingTake
    let plan: ShotPlan
    /// The people, places and RefPack builds the prompts were written for. Absent on takes from before it was kept.
    var cast: String?
}

/// A new shot set up like an earlier take. It is only a draft: making one saves nothing and sends nothing.
struct TakeDraft {
    static let testSeconds = 5.0
    var shot: Shot
    var blocking: BlockingTake
    var plan: ShotPlan
    /// What could not be brought back, in words for the director.
    var missing: [String] = []
}

extension TakeRecord {
    /// Repairs, refinements and new sets change a finished movie. They were never set up as a shot.
    var canReuseSettings: Bool {
        repair == nil && !isRefinement && finish == nil && recomposition == nil && pixelPromotion == nil
            && (origin != "sound" || setup != nil)
    }
}

extension ProductionProject {
    func draft(
        from take: TakeRecord, named name: String, in scene: PrevisScene, id: String = UUID().uuidString,
        adapterFolder: (UUID) throws -> URL
    ) throws -> TakeDraft {
        guard take.canReuseSettings else {
            throw StudioError.message("Choose the original take. A repair or refinement has no shot settings.")
        }
        var draft: TakeDraft
        if let setup = take.setup {
            draft = TakeDraft(shot: setup.shot, blocking: setup.blocking, plan: setup.plan)
        } else {
            guard let shot = scene.shots.first(where: { $0.id == take.shotID }),
                  let blocking = scene.pinnedBlocking(for: shot.id) else {
                throw StudioError.message("This take did not keep its camera, and its shot is no longer in the scene.")
            }
            draft = try TakeDraft(shot: shot, blocking: blocking, plan: take.request.recoveredPlan())
            draft.missing.append(
                "This take is from before ConceptStudio kept the camera and staging. "
                    + "Both come from \(shot.name) as it is now."
            )
        }
        draft.shot.setRenderModel(take.request.renderModel ?? .h3)
        draft.shot.resize(frames: take.request.expectedFrameCount)
        draft.plan.routes = take.request.routes
        draft.plan.fixedSeed = take.request.seed
        // The words this take used. Following the Blockout draft would pick up later edits.
        let words = take.setup.map { $0.plan.shotText(for: $0.shot) } ?? take.request.reviewedPrompt
        if !words.isEmpty { draft.plan.writtenShot = words }
        draft.plan.runName = nil
        draft.plan.runNumberOffset = nil
        draft.plan.routeIfAssigned = nil
        draft.plan.frameHistory = nil
        restoreFrames(from: take, to: &draft)
        if take.ingredients != nil {
            draft.missing.append("Reference sheet: approve one for this shot before rendering with Ingredients.")
        }
        if take.setup == nil, !ShotFrame.restore(from: take.request, to: &draft.shot, plan: &draft.plan) {
            draft.missing.append("Frame: check its shape and size. This take’s own could not be brought back exactly.")
        }
        let placed = Set(scene.entities.compactMap(\.referenceAssetSlug) + draft.shot.referenceAssetSlugs)
        draft.shot.referenceAssetSlugs += draft.plan.routes.map(\.slug).filter { !placed.contains($0) }
        draft.rename(id: id, name: name)
        draft.fit(scene)
        for route in draft.plan.routes {
            guard let issue = routeIssue(for: route, model: draft.shot.model, adapterFolder: adapterFolder)
            else { continue }
            draft.missing.append("\(assets.first { $0.slug == route.slug }?.name ?? route.slug): \(issue)")
        }
        return draft
    }

    /// The picture each end of the take was sent, whatever its source was then and whatever it would give now.
    private func restoreFrames(from take: TakeRecord, to draft: inout TakeDraft) {
        for endpoint in ShotFrameEndpoint.allCases {
            draft.plan.setSource(.none, for: endpoint)
            guard let input = take.inputs.first(where: { $0.slot == endpoint.branch.rawValue }) else { continue }
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: directory),
                  (try? RunArtifacts.sha256(of: url)) == input.digest else {
                draft.missing.append("\(endpoint.rawValue): the original picture is missing or changed. Choose one.")
                continue
            }
            draft.plan.setSource(.picture(input.retainedPath), for: endpoint)
        }
    }
}

private extension TakeDraft {
    /// Fresh ids throughout, so the draft can sit beside the shot it came from.
    mutating func rename(id: String, name: String) {
        shot.id = id
        shot.name = name
        shot.results = []
        for index in shot.camera.marks.indices {
            shot.camera.marks[index].id = "\(id)_camera_\(index)"
        }
        for index in shot.dialogue.indices {
            shot.dialogue[index].id = "\(id)_dialogue_\(index)"
        }
        blocking.id = "\(id)_take"
        blocking.name = name
        shot.blockingTakeID = blocking.id
        var count = 0
        for track in blocking.tracks.indices {
            for mark in blocking.tracks[track].marks.indices {
                count += 1
                blocking.tracks[track].marks[mark].id = "\(blocking.id)_m\(count)"
            }
        }
    }

    /// Let go of anyone and anything the scene no longer has.
    mutating func fit(_ scene: PrevisScene) {
        let present = Set(scene.entities.map(\.id))
        let staged = blocking.tracks.count
        blocking.tracks.removeAll { !present.contains($0.entityID) }
        for track in blocking.tracks.indices {
            for mark in blocking.tracks[track].marks.indices
                where blocking.tracks[track].marks[mark].boardID.map({ !present.contains($0) }) == true {
                blocking.tracks[track].marks[mark].boardID = nil
            }
        }
        if blocking.tracks.count < staged {
            missing.append("Staging: someone in this take is no longer in the scene.")
        }
        shot.camera.trackIDs.removeAll { !present.contains($0) }
        if let mount = shot.camera.mountID, !present.contains(mount) {
            shot.camera.mountID = nil
            missing.append("Camera: what it was mounted on is no longer in the scene.")
        }
        if let plate = shot.plateID, !scene.plates.contains(where: { $0.id == plate }) {
            shot.plateID = nil
            missing.append("Location picture: no longer in the scene.")
        }
        shot.asks.removeAll { !present.contains($0.entityID) }
        shot.notes.characters.removeAll { !present.contains($0.entityID) }
        for index in shot.dialogue.indices
            where shot.dialogue[index].speakerID.map({ !present.contains($0) }) == true {
            shot.dialogue[index].speakerID = nil
        }
    }
}

private extension TakeRequest {
    /// An older take kept no plan, only the request it became. Values the graph already starts with stay unset.
    func recoveredPlan() throws -> ShotPlan {
        var plan = ShotPlan()
        plan.requestedSeconds = requestedSeconds
        plan.branches = branches.intersection(ShotPlan.allowedBranches).union([.manualPrompts])
            .subtracting(ShotFrameEndpoint.allCases.map(\.branch))
        plan.controls = [:]
        guard renderModel != .ltx25 else { return plan }
        let template = try ShotPlan.graph()
        plan.controls = controls
        plan.overrides = plan.generationOverrides.filter { address, value in
            template.value(at: address) != value || address == ShotPlan.style
        }
        return plan
    }
}

extension StudioSession {
    /// Adds the draft after the take's shot and opens it. Undo takes it out again.
    func useSettings(of take: TakeRecord, in sceneID: SceneID) {
        openScene(sceneID, shotID: take.shotID)
        guard let production, let store = sceneShots, let scene = store.currentScene,
              scene.id == sceneID else { return }
        do {
            guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
            let source = take.setup?.shot.name ?? scene.shots.first { $0.id == take.shotID }?.name ?? "Shot"
            let draft = try production.draft(
                from: take, named: "\(source) again", in: scene, adapterFolder: adapterLibrary.resolve
            )
            try openDraft(draft, after: take.shotID, in: sceneID, project: production, store: store)
            message = "Opened “\(draft.shot.name)” with this take’s settings. Nothing has been rendered."
            if !draft.missing.isEmpty {
                errorMessage = "Before you render “\(draft.shot.name)”, check:\n"
                    + draft.missing.map { "• " + $0 }.joined(separator: "\n")
            }
        } catch { errorMessage = Self.describe(error) }
    }

    func restyle(_ take: TakeRecord, in sceneID: SceneID, style: String) {
        guard let production, let store = sceneShots, let scene = store.currentScene,
              scene.id == sceneID, let last = scene.shots.last else { return }
        do {
            guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
            let draft = try production.restyleDraft(
                from: take, in: scene, style: style, adapterFolder: adapterLibrary.resolve
            )
            try openDraft(draft, after: last.id, in: sceneID, project: production, store: store)
            message = "Restyle draft ready. Check the prompt and references for the new look before rendering."
            if !draft.missing.isEmpty { errorMessage = draft.missing.joined(separator: "\n") }
        } catch { errorMessage = Self.describe(error) }
    }

    /// Append the test so a later shot's "previous shot" still points at the original.
    func makeScreenTest(for shotID: ShotID, plan: ShotPlan, frame: ShotFrameChoice? = nil) {
        guard let production, let store = sceneShots, let scene = store.currentScene,
              let shot = scene.shots.first(where: { $0.id == shotID }),
              let last = scene.shots.last?.id, plan.recipe(for: shot) == .longTake else { return }
        do {
            guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
            guard let blocking = scene.pinnedBlocking(for: shotID) else {
                throw StudioError.message("Restore the staging for this shot before making a screen test.")
            }
            var draft = TakeDraft(shot: shot, blocking: blocking, plan: plan)
            draft.rename(id: UUID().uuidString, name: "\(shot.name) · Screen test")
            if let frame {
                draft.shot.canvas = frame.canvas
                draft.plan.applyFrame(frame)
            }
            draft.shot.resize(frames: ShotPlan.frameCount(seconds: TakeDraft.testSeconds))
            // A Blockout prompt belongs to the old scene revision. Keep its words editable on the copy.
            draft.plan.writtenShot = plan.shotText(for: shot)
            draft.shot.prompt = nil
            draft.shot.editFrameCount = nil
            draft.shot.guideFrames = []
            draft.shot.dialogue = []
            draft.shot.scratchAudio = nil
            draft.plan.requestedSeconds = TakeDraft.testSeconds
            draft.plan.runName = nil
            draft.plan.runNumberOffset = nil
            draft.plan.frameHistory = nil
            draft.plan.timedGuide = nil
            // The restyle guide is the whole original movie, so it cannot guide a 5-second test.
            draft.plan.restyle = nil
            draft.plan.h3BeatStarts = nil
            draft.plan.controls["27.frozen_steps"] = nil
            draft.plan.branches.remove(.controlVideo)
            draft.plan.setSource(.none, for: .last)
            if draft.plan.source(for: .first) == .previousShot {
                draft.plan.setSource(.none, for: .first)
            }
            try openDraft(draft, after: last, in: scene.id, project: production, store: store)
            message = "Screen test ready. Check the words and review the price before rendering."
        } catch { errorMessage = Self.describe(error) }
    }

    /// The written shot, cast methods and render settings live beside the scene, so a copy needs its own.
    func duplicateShot(_ shotID: ShotID) throws {
        guard let production, let store = sceneShots, let scene = store.currentScene,
              let shot = scene.shots.first(where: { $0.id == shotID }) else { return }
        guard !store.isReadOnly else { throw ShotsEditingError.readOnly }
        var plan = try production.plan(sceneID: scene.id, shot: shot, scene: scene)
        plan.runName = nil
        plan.runNumberOffset = nil
        plan.frameHistory = nil
        try store.copyShot(shotID) { try production.savePlan(plan, sceneID: scene.id, shotID: $0) }
    }

    private func openDraft(
        _ draft: TakeDraft, after source: ShotID, in sceneID: SceneID, project production: ProductionProject,
        store: ShotsStore
    ) throws {
        try production.savePlan(draft.plan, sceneID: sceneID, shotID: draft.shot.id)
        try store.perform(.restoreShot(sceneID, draft.shot, blocking: draft.blocking, after: source))
        store.selectShot(draft.shot.id)
        shotStep = .setup
    }
}
