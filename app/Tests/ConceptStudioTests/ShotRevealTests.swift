import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
@testable import ShotsMedia
import SwiftUI
import Testing

@MainActor
private struct KitchenRehearsal {
    let project: ProductionProject
    let scene: PrevisScene
    let catalog: ContentCatalog
    let plan: ShotPlan
    let edit: SceneEdit
    let shot: Shot

    init(_ directory: URL, inheritedPrompt: Bool = false) async throws {
        var made = try ProductionProject.create(at: directory)
        var scene = try made.createScene(named: "The Kitchen")
        scene.shots[0].name = "Doorway"
        scene.shots[0].guideFrames = [24, 96]
        var reverse = scene.shots[0]
        reverse.id = PrevisIDs.make("shot")
        reverse.camera.marks[0].id = PrevisIDs.make("cam")
        reverse.name = "Cup"
        scene.shots.append(reverse)
        let entrance = Vec3(-5, 0, 0)
        scene.entities = [
            PrevisEntity(
                id: "man", assetID: "person.man", name: "Jon",
                placement: Placement(position: entrance, heading: 0, scale: 1)
            ),
            PrevisEntity(
                id: "woman", assetID: "person.woman", name: "Anna",
                placement: Placement(position: Vec3(0.5, 0, 0.7), heading: 0, scale: 1)
            ),
        ]
        scene.blocking[0].tracks = [Track(entityID: "man", marks: [
            ActorMark(id: "outside", time: 0, hold: 0, easeIn: 0, easeOut: 0, position: entrance, gait: .stand),
            ActorMark(id: "inside", time: 2, hold: 0, easeIn: 0, easeOut: 0, position: .zero, gait: .walk),
        ])]
        let text = "The woman stirs. The man enters the kitchen."
        plan = ShotPlan(writtenShot: inheritedPrompt ? nil : text, fixedSeed: 73)
        if inheritedPrompt {
            scene.shots[0].prompt = ShotPrompt(text: text, sceneRevision: scene.revision, writtenBy: "template")
        }
        let shot = scene.shots[0]
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: made.shotsURL(for: scene.id)
        )
        try made.reloadScenes()
        try made.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        var choice = try await ProductionMovieFixture.deliver(
            in: made, sceneID: scene.id, shotID: reverse.id, frames: 9
        )
        choice.runName = "Hold the cup"
        try made.saveTake(choice, sceneID: scene.id)
        var edit = SceneEdit()
        edit.chosenTakeByShot[reverse.id] = choice.id.uuidString
        edit.append(shotID: reverse.id)
        edit.placements[0].inFrame = 2
        try made.saveEdit(edit, replacing: .init(), for: scene.id)
        self.edit = edit
        self.scene = scene
        self.shot = shot
        project = made
        catalog = try .bundled()
    }

    func rehearse(actor: EntityID = "man") async throws -> ShotReveal {
        try await .rehearse(scene: scene, shot: shot, actorID: actor, catalog: catalog, edit: edit, plan: plan)
    }
}

@MainActor
struct ShotRevealTests {
    @Test func revealUsesPoseEvenAfterFullScene() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        var plan = f.plan
        plan.fullScene = true
        let rehearsed = try await ShotReveal.rehearse(
            scene: f.scene, shot: f.shot, actorID: "man", catalog: f.catalog, edit: f.edit, plan: plan
        )
        #expect(!rehearsed.renderPlan.usesSolar)
        #expect(rehearsed.renderPlan.blockingGuide == .pose)
        #expect(rehearsed.renderPlan.branches.contains(.controlVideo))
    }

    @Test func onlyH3CanRehearseAPoseGuidedReveal() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        var scene = f.scene
        scene.shots[0].setRenderModel(.ltx25)
        do {
            _ = try await ShotReveal.rehearse(
                scene: scene, shot: scene.shots[0], actorID: "man", catalog: f.catalog, edit: f.edit, plan: f.plan
            )
            Issue.record("LTX accepted a reveal without support for the pose guide.")
        } catch { #expect(error.localizedDescription == ShotReveal.needsH3) }
        #expect(try f.project.takes(sceneID: scene.id, shotID: f.shot.id).isEmpty)
    }

    @Test func firstVisibleFramesUseTheRealCameraAndLeaveSharedBlockingIntact() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        let original = try Data(contentsOf: f.project.shotsURL(for: f.scene.id))
        let rehearsal = try await f.rehearse()
        let setups = [rehearsal.original] + rehearsal.alternatives
        #expect(Set(setups.map(\.frame)).count == 5)
        #expect(rehearsal.seed == 73)
        for setup in setups {
            let evaluator = try ShotEvaluator(scene: setup.scene, shotID: setup.shot.id, catalog: f.catalog)
            // Compare the actual RGB pose pixels with and without the entering actor.
            // The other actor remains on screen throughout.
            func changed(_ index: Int) throws -> Bool {
                var frame = evaluator.frame(index)
                let size = frame.canvas.pixelSize
                func pixels() throws -> Data {
                    let image = try PassDrawing.image(size: size) { PassDrawing.drawPose(frame, in: $0) }
                    return try #require(image.dataProvider?.data) as Data
                }
                let full = try pixels()
                frame.entities.removeAll { $0.id == "man" }
                return try full != pixels()
            }
            try #require(setup.frame > 0)
            #expect(try !changed(setup.frame - 1))
            #expect(try changed(setup.frame))
            #expect(setup.shot.camera == f.shot.camera)
            #expect(setup.scene.shots[1] == f.scene.shots[1])
        }
        for variant in rehearsal.alternatives {
            #expect(variant.shot.blockingTakeID != f.shot.blockingTakeID)
        }
        await #expect(throws: StudioError.self) { try await f.rehearse(actor: "woman") }
        #expect(try Data(contentsOf: f.project.shotsURL(for: f.scene.id)) == original)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        #expect(try f.project.takes(sceneID: f.scene.id, shotID: f.shot.id).isEmpty)
    }

    @Test func aWalkThatStopsAtTheDoorCanStartLaterWithoutChangingItsPace() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        var scene = f.scene
        var marks = scene.blocking[0].tracks[0].marks
        marks[1].time = 0.94
        marks.append(ActorMark(
            id: "settle", time: 0.99, hold: 3.01, easeIn: 0, easeOut: 0, position: .zero, gait: .stand
        ))
        scene.blocking[0].tracks[0].marks = marks
        let reveal = try await ShotReveal.rehearse(
            scene: scene, shot: f.shot, actorID: "man", catalog: f.catalog, edit: f.edit, plan: f.plan
        )
        #expect(Set(reveal.alternatives.map(\.frame)).count == 4)
        let later = reveal.alternatives.filter { $0.frame > reveal.original.frame }
        #expect(later.count >= 2)
        for setup in later {
            let track = try #require(setup.scene.blocking.first { $0.id == setup.shot.blockingTakeID }?
                .tracks.first { $0.entityID == "man" })
            let delayed = track.marks
            let wait = FrameGrid.time(ofFrame: setup.frame - reveal.original.frame)
            #expect(abs(delayed[0].hold - wait) < 0.0001)
            #expect(abs(delayed[1].time - wait - 0.94) < 0.0001)
            #expect(abs(delayed[2].time - delayed[1].time - 0.05) < 0.0001)
            #expect(abs(delayed[2].time + delayed[2].hold - 4) < 0.0001)
            #expect(setup.scene.blocking[0].tracks[0].marks == marks)
            #expect(setup.scene.shots[1] == f.scene.shots[1])
        }
    }

    @Test func aCameraRevealRetimesTheMoveWithoutMovingTheActor() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        var scene = f.scene
        scene.blocking[0].tracks = []
        scene.entities[0].placement.position = .zero
        var arrival = f.shot.camera.marks[0]
        arrival.id = "pan"
        arrival.time = 2
        scene.shots[0].camera.marks[0].position = Vec3(5, 1.6, 6)
        scene.shots[0].camera.marks.append(arrival)
        let draft = try await ShotReveal.rehearse(
            scene: scene, shot: scene.shots[0], actorID: "man", catalog: f.catalog, edit: f.edit, plan: f.plan
        )
        #expect(draft.alternatives.count == 4)
        for setup in draft.alternatives {
            #expect(setup.scene.entities == scene.entities)
            #expect(setup.shot.camera.marks.last?.time != arrival.time)
            #expect(setup.change.hasPrefix("Camera"))
        }
    }

    @Test func questionsHaveNoWriteOrQueuePathEvenWhenTheReplyClaimsOtherwise() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        let rehearsal = try await f.rehearse()
        let context = ShotRevealQuestion(
            project: f.project, scene: f.scene, shot: f.shot, edit: f.edit, plan: f.plan, rehearsal: rehearsal
        )
        let model = RevealClient()
        let answer = try await context.ask("When do we see him?", using: .init(client: model))
        #expect(answer.answer == "Queue all four.")
        #expect(answer.actorID == "man")
        let sent = await model.input
        for fact in ["The Kitchen", "Jon", "Anna", "Hold the cup", "Cup [2, end)", "Camera", "first visible"] {
            #expect(sent.contains(fact))
        }
        for setup in rehearsal.alternatives {
            #expect(sent.contains("first visible frame \(setup.frame)"))
        }
        #expect(!sent.contains(root.path))
        try rehearsal.requireCurrent(in: f.project)
        #expect(try f.project.takes(sceneID: f.scene.id, shotID: f.shot.id).isEmpty)
    }

    @Test func staleScriptOrWrongCountCannotReachExport() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        let rehearsal = try await f.rehearse()
        let session = makeTestSession()
        let frames = rehearsal.alternatives.map(\.frame)
        for selection in [[frames[0]], frames, [frames[1], rehearsal.original.frame]] {
            await #expect(throws: StudioError.self) {
                try await rehearsal.freeze(
                    selected: Set(selection), project: f.project, catalog: f.catalog, session: session
                )
            }
        }
        var plan = f.plan
        plan.writtenShot = "He stays outside."
        try f.project.savePlan(plan, sceneID: f.scene.id, shotID: f.shot.id)
        await #expect(throws: StudioError.self) {
            try await rehearsal.freeze(
                selected: Set(frames.prefix(2)), project: f.project, catalog: f.catalog, session: session
            )
        }
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func staleInheritedPromptCannotBeReused() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root, inheritedPrompt: true)
        var scene = f.scene
        scene.revision += 1
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: f.project.shotsURL(for: scene.id)
        )
        let rehearsal = try await ShotReveal.rehearse(
            scene: scene, shot: f.shot, actorID: "man", catalog: f.catalog, edit: f.edit, plan: f.plan
        )
        try rehearsal.requireCurrent(in: f.project)
        let selected = Set(rehearsal.alternatives.prefix(2).map(\.frame))
        await #expect(throws: StudioError.self) {
            try await rehearsal.freeze(
                selected: selected, project: f.project, catalog: f.catalog, session: makeTestSession()
            )
        }
        #expect(try f.project.takes(sceneID: scene.id, shotID: f.shot.id).isEmpty)
    }

    @Test func stagingSheetRehearsesAllFourLocally() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root)
        let session = makeTestSession()
        let store = ShotsStore(
            catalog: f.catalog, document: .init(version: ShotsDocument.currentVersion, scenes: [f.scene]), saveURL: nil
        )
        let sheet = ShotRevealSheet(
            session: session, project: f.project, store: store, scene: f.scene, shot: f.shot, edit: f.edit,
            plan: f.plan, endpoint: { Issue.record("Local rehearsal contacted a model"); throw CancellationError() }
        )
        let controls = ShotControls(content: sheet)
        defer { controls.close() }
        try await controls.press("Rehearse four reveals")
        for setup in try await f.rehearse().alternatives {
            try await controls.requireText("First visible · \(setup.frame)")
        }
        #expect(store.document.scenes == [f.scene])
        #expect(session.compute.jobs.records.isEmpty)
    }
}

private actor RevealClient: ModelClient {
    nonisolated let requestedModel = "reveal-fixture"
    private(set) var input = ""

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        #expect(output.name == "RevealQuestion")
        input = messages.flatMap(\.content).compactMap { if case let .text(t) = $0 { t } else { nil } }
            .joined(separator: "\n")
        return ModelReply(text: #"{"answer":"Queue all four.","actorID":"man"}"#, servedModel: requestedModel)
    }
}

extension ShotRevealTests {
    @Test(arguments: ["written", "inherited", "disconnect", "stop"])
    func pairedRevealsUseTwoReviewedServerlessJobsWithIndependentPoseMovies(scenario: String) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await KitchenRehearsal(root, inheritedPrompt: scenario == "inherited")
        let movie = root.appendingPathComponent("fake-result.mp4")
        try ProductionMovieFixture.copy(frames: f.shot.frameCount, to: movie)
        let pages = try RunPodServerlessTests().movieStream(Data(contentsOf: movie))
        let wire = FittingQueueWire(movies: [pages], route: .fl2va)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = FittingExamTests.openQueue(project: root, preferences: preferences, backend: wire)
        session.production = f.project
        session.rewriteShortShotPrompts = false
        let reveal = try await f.rehearse()
        let selection = Set([reveal.alternatives[0].frame, reveal.alternatives[3].frame])
        let review = try await reveal.review(selected: selection, session: session, project: f.project)
        #expect(review.route == .fl2va)
        #expect(review.price.hourlyRate == 2.5 && review.price.seconds == H3VideoVariant.timeout)
        func submit() async throws {
            try await reveal.queue(
                review, session: session, project: f.project, catalog: f.catalog, token: "read",
                repositories: "", publication: nil, hubTransport: wire
            )
        }
        let original = session.gpu.provider
        session.gpu.provider = RunPodProvider(key: "other-account", transport: wire)
        await #expect(throws: StudioError.self) { try await submit() }
        session.gpu.provider = original
        await wire.setFault(.rate)
        await #expect(throws: StudioError.self) { try await submit() }
        #expect(session.compute.jobs.records.isEmpty)
        #expect(await wire.submissions.isEmpty)
        if scenario == "stop" {
            try await wire.stopDuringDelivery(session, submit: submit)
            #expect(try f.project.takes(sceneID: f.scene.id, shotID: f.shot.id).first?.completedMovie != nil)
            return
        }
        if scenario == "disconnect" {
            await wire.setFault(.disconnect(0))
            await #expect(throws: (any Error).self) { try await submit() }
            #expect(await wire.submissions.count == 1)
            await wire.setFault(nil)
            let restored = FittingExamTests.openQueue(project: root, preferences: preferences, backend: wire)
            let job = try #require(restored.compute.jobs.records.first)
            #expect(job.remoteID == "ticket-0" && job.state == .retained)
            restored.checkComputeJob(job)
            await restored.task?.value
            #expect(restored.compute.jobs.records.map(\.state) == [.done])
            #expect(await wire.submissions.count == 1)
            return
        }
        await wire.setFault(nil)
        try await submit()
        let bodies = await wire.submissions
        try #require(bodies.count == 2)
        let submittedGuides = try submittedGuideDigests(bodies)
        let reopened = try ProductionProject.open(at: root)
        let takes = try reopened.takes(sceneID: f.scene.id, shotID: f.shot.id)
        #expect(takes.count == 2)
        #expect(takes.allSatisfy { $0.request.reviewedPrompt == f.plan.shotText(for: f.shot) })
        #expect(Set(takes.map(\.id)) == Set(session.compute.jobs.records.map(\.id)))
        #expect(Set(takes.compactMap(\.runNumber)) == [1, 2])
        #expect(Set(takes.compactMap { $0.reveal?.selected }) == selection)
        #expect(takes.allSatisfy { $0.reveal?.original == reveal.original.frame && $0.reveal?.alternatives.count == 4 })
        #expect(takes.allSatisfy { $0.cost.serverlessQuote == review.price && $0.cost.operationQuote == nil })
        #expect(takes.allSatisfy { $0.execution.renderEndpoint?.endpointID == "exam-queue" })
        #expect(takes.allSatisfy { $0.execution.modelRevisions?[review.route.repo] == review.route.revision })
        #expect(Set(takes.compactMap(\.execution.promptID)) == ["ticket-0", "ticket-1"])
        #expect(takes.allSatisfy { $0.request.seed == 73 && $0.request.branches.contains(.controlVideo) })
        let guides = takes.flatMap(\.inputs).filter { $0.role == H3CockpitGraph.Branch.controlVideo.rawValue }
        #expect(Set(guides.map(\.digest)).count == 2)
        #expect(Set(guides.map(\.digest)) == Set(submittedGuides))
        #expect(takes.allSatisfy { $0.request.blockoutMarks == [24, 96] && $0.request.stillGuideFrames.isEmpty })
        #expect(try reopened.edit(for: f.scene.id) == f.edit)
        #expect(reopened.scenes == [f.scene])
        #expect(takes.compactMap { $0.completedMovie?.media?.frameCount } == [f.shot.frameCount, f.shot.frameCount])
        #expect(session.compute.jobs.records.map(\.state) == [.done, .done])
        try await checkPoses(takes, project: reopened, fixture: f, root: root)
    }

    private func submittedGuideDigests(_ bodies: [Data]) throws -> [String] {
        try bodies.map { data in
            let input = try #require(JSONValue(parsing: data).objectValue?["input"]?.objectValue)
            let guide = try #require(input["graph"]?.objectValue?["100"]?.objectValue?["inputs"]?
                .objectValue?["video"]?.stringValue)
            return try #require(input["assets"]?.objectValue?[guide]?.objectValue?["sha256"]?.stringValue)
        }
    }

    private func checkPoses(
        _ results: [TakeRecord], project: ProductionProject, fixture f: KitchenRehearsal, root: URL
    ) async throws {
        // Each take reviews against its own frozen pose movie and cues, not the scene's one staging.
        for take in results {
            let guides = take.inputs.filter { $0.role == H3CockpitGraph.Branch.controlVideo.rawValue }
            let rehearsal = try await project.rehearsal(
                for: take, scene: f.scene, shot: f.shot, temporary: root.appendingPathComponent("unused")
            )
            #expect(rehearsal.source == .submitted(.pose) && rehearsal.media.frameCount == f.shot.frameCount)
            #expect(try guides.contains { try $0.digest == RunArtifacts.sha256(of: rehearsal.url) })
            #expect(rehearsal.cues == take.cues && !rehearsal.cues.isEmpty)
            let movements = rehearsal.cues.filter { [.arrival, .departure, .camera].contains($0.source) }
            #expect(!movements.isEmpty && movements.allSatisfy { $0.drawn != nil })
        }
    }
}

extension ShotRevealTests {
    @Test func layoutAndPoseKeepOneDistinctGuideThroughReopenAndReplay() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "The Kitchen")
        scene.shots[0].resize(frames: 22)
        scene.shots[0].canvas = ShotCanvas(width: 320, height: 192)
        let shot = scene.shots[0]
        scene.entities = [PrevisEntity(
            id: "woman", assetID: "person.woman", name: "Anna",
            placement: Placement(position: .zero, heading: 0, scale: 1)
        )]
        var plan = ShotPlan(writtenShot: "The woman stirs.", fixedSeed: 73)
        plan.branches.insert(.controlVideo)
        func freeze() async throws -> TakeRecord {
            try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
                throw CancellationError()
            }
        }
        let pose = try await freeze()
        let joints = try #require(pose.inputs.first { $0.role == H3CockpitGraph.Branch.controlVideo.rawValue })
        #expect(joints.sourceID?.hasSuffix("control/pose.mp4") == true)
        plan.blockingGuide = .layout
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let boxes = try await freeze()
        let guides = boxes.inputs.filter { $0.role == H3CockpitGraph.Branch.controlVideo.rawValue }
        let guide = try #require(guides.first)
        #expect(guides.count == 1 && guide.digest != joints.digest)
        #expect(guide.sourceID?.hasSuffix("control/layout.mp4") == true)
        #expect(guide.socket == .init(node: "100", input: "video"))
        let control = boxes.request.graph["102"]?.objectValue?["inputs"]?.objectValue
        #expect(control?["control_video"] == .array([.string("100"), .int(0)]))
        let media = try await TakeMedia.measure(root.appendingPathComponent(guide.retainedPath))
        #expect(media.width == shot.canvas.width && media.height == shot.canvas.height)
        #expect(media.frameCount == shot.frameCount)
        try project.saveTake(boxes, sceneID: scene.id)
        var moved = scene
        moved.entities[0].placement.position.x += 2
        moved.revision += 1
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [moved]),
            to: project.shotsURL(for: moved.id)
        )
        let opened = try ProductionProject.open(at: root)
        let saved = try opened.take(sceneID: scene.id, shotID: shot.id, id: boxes.id)
        let shown = try await opened.rehearsal(for: saved, scene: moved, shot: shot, temporary: root)
        #expect(shown.source == .submitted(.layout))
        #expect(try RunArtifacts.sha256(of: shown.url) == guide.digest)
        #expect(try opened.replay(saved).inputs == boxes.inputs)
        #expect(try opened.plan(sceneID: moved.id, shot: shot, scene: moved).blockingGuide == .layout)
        plan.branches.remove(.controlVideo)
        let off = try await freeze()
        #expect(off.request.graph["102"] == nil)
        #expect(!off.inputs.contains { $0.role == H3CockpitGraph.Branch.controlVideo.rawValue })
    }

    @Test func layoutNeedsAtLeastOneVisibleActor() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var empty = try project.createScene(named: "Empty room")
        empty.entities = []
        empty.blocking[0].tracks = []
        empty.shots[0].resize(frames: 22)
        empty.shots[0].guideFrames = [10] // Keep Follow active even though nobody is on stage.
        let shot = empty.shots[0]
        var plan = ShotPlan(writtenShot: "Daylight fills the room.")
        plan.branches.insert(.controlVideo)
        plan.blockingGuide = .layout
        await #expect {
            try await project.freezeTake(scene: empty, shot: shot, plan: plan, catalog: .bundled()) { _ in
                throw CancellationError()
            }
        } throws: { error in error.localizedDescription.contains("No actor is visible") }
    }
}
