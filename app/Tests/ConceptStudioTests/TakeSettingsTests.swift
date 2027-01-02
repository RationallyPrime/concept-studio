import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// A take's settings come back as a new shot the director can edit. The take, its shot and Compute are left alone.
@MainActor @Suite("Use a take's settings")
struct TakeSettingsTests {
    private let defaults = IsolatedDefaults()
    private let root = temporaryTestDirectory("take-settings")
    private let session: StudioSession
    private let scene: PrevisScene
    private let store: ShotsStore
    private let opening: ShotFrameSource
    private let route: ShotRoute

    init() throws {
        session = StudioSession(
            preferences: defaults.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: root)
        // H3 needs a trained look for anyone in the cast.
        let weights = root.appendingPathComponent("ava.safetensors")
        try Data("ava weights".utf8).write(to: weights)
        let adapter = try HubImportedAdapter(
            id: UUID(),
            source: .init(
                kind: .model, repo: "example/ava", commit: String(repeating: "a", count: 40),
                path: "ava.safetensors", sha256: RunArtifacts.sha256(of: weights)
            ),
            variant: .fl2va, trigger: ""
        )
        try adapter.install(weights, into: root)
        var ava = project.newAsset(name: "Ava", role: .character)
        ava.importedAdapters = [adapter]
        try project.storeAsset(ava)
        route = ShotRoute(slug: "ava", method: .adapter, strength: 0.8, importedAdapterID: adapter.id)
        var scene = try project.createScene(named: "Window")
        scene.entities = [PrevisEntity(
            id: "ava", assetID: "person.woman", name: "Ava",
            placement: .init(position: Vec3(1, 0, 0), heading: 0, scale: 1), referenceAssetSlug: "ava"
        )]
        scene.shots[0].resize(frames: 22)
        scene.shots[0].camera.marks[0].focalLength = 50
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let picture = root.appendingPathComponent("opening.png")
        let canvas = try #require(CGContext(
            data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ))
        try StillWriter.writePNG(#require(canvas.makeImage()), to: picture)
        opening = try project.importFramePicture(picture)
        session.production = project
        session.openScene(scene.id)
        store = try #require(session.sceneShots)
        self.scene = try #require(store.currentScene)
    }

    private func clean() {
        defaults.remove()
        try? FileManager.default.removeItem(at: root)
    }

    private func freeze() async throws -> TakeRecord {
        let project = try #require(session.production)
        var plan = ShotPlan(writtenShot: "Ava looks up.", routes: [route])
        plan.setSource(opening, for: .first)
        plan.controls[ShotPlan.steps.fieldID] = .int(12)
        plan.branches.remove(.controlVideo)
        let take = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()
        ) { _ in throw CancellationError() }
        _ = try project.publishNewTake(take, sceneID: scene.id)
        return try project.take(sceneID: scene.id, shotID: take.shotID, id: take.id)
    }

    @Test func theDraftHasTheTakesOwnCameraStagingPictureAndSeedAfterTheShotMovedOn() async throws {
        defer { clean() }
        let take = try await freeze()
        // The director carries on: another lens, Ava somewhere else, other words.
        var mark = scene.shots[0].camera.marks[0]
        mark.focalLength = 85
        try store.perform(.updateCameraMark(take.shotID, mark))
        try store.perform(.setPlacement("ava", .init(position: Vec3(-3, 0, 2), heading: 1, scale: 1)))
        let project = try #require(session.production)
        try project.savePlan(ShotPlan(writtenShot: "Ava leaves."), sceneID: scene.id, shotID: take.shotID)
        let original = try #require(store.currentScene?.shots.first)

        session.useSettings(of: take, in: scene.id)
        #expect(session.errorMessage == nil)
        let shots = try #require(store.currentScene?.shots)
        #expect(shots.count == 2 && shots[0] == original)
        let draft = try #require(store.currentShot)
        #expect(draft.id == shots[1].id && draft.frameCount == 22)
        #expect(draft.camera.marks.map(\.focalLength) == [50])
        let staging = store.currentScene?.blocking.first { $0.id == draft.blockingTakeID }
        #expect(staging?.tracks.first?.marks.first?.position == Vec3(1, 0, 0))
        let plan = try project.plan(sceneID: scene.id, shot: draft, scene: store.currentScene)
        #expect(plan.fixedSeed == take.request.seed && plan.writtenShot == "Ava looks up.")
        #expect(plan.routes == [route])
        #expect(plan.controls[ShotPlan.steps.fieldID] == .int(12))
        guard case let .picture(path) = plan.source(for: .first) else { Issue.record("No opening picture"); return }
        let sent = try #require(take.inputs.first { $0.slot == ShotFrameEndpoint.first.branch.rawValue })
        #expect(path == sent.retainedPath)

        // It is a draft: nothing queued, no take, and one undo removes it.
        #expect(session.compute.jobs.records.isEmpty && !session.busy)
        try #require(session.flushShots())
        let saved = try ProductionProject.open(at: root)
        #expect(saved.brokenScenes.isEmpty && saved.scenes.first?.shots.count == 2)
        #expect(try saved.takes(sceneID: scene.id, shotID: draft.id).isEmpty)
        #expect(try project.plan(sceneID: scene.id, shot: original).writtenShot == "Ava leaves.")
        store.undo()
        #expect(store.currentScene?.shots == [original])
    }

    @Test func aDuplicatedShotKeepsItsWordsCastAndSettingsAsItsOwn() throws {
        defer { clean() }
        let project = try #require(session.production)
        let original = scene.shots[0]
        var plan = ShotPlan(writtenShot: "Ava looks up.", routes: [route])
        plan.fixedSeed = 72
        plan.controls[ShotPlan.steps.fieldID] = .int(12)
        plan.runName = "Night test"
        try project.savePlan(plan, sceneID: scene.id, shotID: original.id)

        try session.duplicateShot(original.id)
        let copy = try #require(store.currentShot)
        #expect(copy.id != original.id && store.currentScene?.shots.map(\.id) == [original.id, copy.id])
        var expected = plan
        expected.runName = nil
        #expect(try project.plan(sceneID: scene.id, shot: copy, scene: store.currentScene) == expected)

        try project.editPlan(copy, in: scene) { $0.writtenShot = "Ava leaves." }
        #expect(try project.plan(sceneID: scene.id, shot: original, scene: store.currentScene) == plan)
        store.undo()
        #expect(try project.plan(sceneID: scene.id, shot: copy, scene: store.currentScene) == expected)
        store.undo()
        #expect(store.currentScene?.shots == [original])
    }

    @Test func missingPiecesAreNamedAndNothingIsSwappedIn() async throws {
        defer { clean() }
        var take = try await freeze()
        // A take from before settings were kept, whose picture, cast member and actor have since gone.
        take.setup = nil
        take.request.routes.append(.init(slug: "old-coat", method: .refpack, buildID: "v1"))
        let sent = try #require(take.inputs.first { $0.slot == ShotFrameEndpoint.first.branch.rawValue })
        try FileManager.default.removeItem(at: root.appendingPathComponent(sent.retainedPath))
        // The shot has been reframed since. The take's own shape is in its request.
        try store.perform(.setCanvas(take.shotID, ShotCanvas(width: 1024, height: 576)))
        session.useSettings(of: take, in: scene.id)
        let notice = try #require(session.errorMessage)
        #expect(notice.contains("Both come from \(scene.shots[0].name) as it is now"))
        #expect(notice.contains("First frame: the original picture is missing"))
        #expect(notice.contains("old-coat"))
        let draft = try #require(store.currentShot)
        let plan = try #require(session.production).plan(sceneID: scene.id, shot: draft, scene: store.currentScene)
        #expect(plan.source(for: .first) == .none && plan.fixedSeed == take.request.seed)
        #expect(try ShotFrame(shot: draft, plan: plan).resolution() == ShotFrame.resolution(for: take.request))
        #expect(!notice.contains("Frame: check"))
        #expect(plan.controls[ShotPlan.steps.fieldID] == .int(12))
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func anActorWhoLeftTheSceneIsReportedInsteadOfBreakingIt() async throws {
        defer { clean() }
        var take = try await freeze()
        let setup = try #require(take.setup)
        var shot = setup.shot
        shot.notes.characters = [.init(entityID: "ava", appearance: "Wet hair.")]
        take.setup = TakeSetup(shot: shot, blocking: setup.blocking, plan: setup.plan)
        try store.perform(.deleteEntities(["ava"]))
        session.useSettings(of: take, in: scene.id)
        #expect(session.errorMessage?.contains("no longer in the scene") == true)
        let draft = try #require(store.currentShot)
        #expect(draft.id != take.shotID && draft.notes.characters.isEmpty)
        #expect(store.currentScene?.blocking.first { $0.id == draft.blockingTakeID }?.tracks.isEmpty == true)
        try store.flush()
        #expect(try ProductionProject.open(at: root).brokenScenes.isEmpty)
    }

    /// Older takes kept only their request. Named, custom and LTX sizes all come back as they were sent.
    @Test(arguments: [
        ["18": ["aspect_ratio": JSONValue.string("16:9"), "aspect_ratio.megapixels": .double(0.9)]],
        ["18": ["aspect_ratio": .string("21:9"), "aspect_ratio.megapixels": .double(0.5)]],
        ["18": ["aspect_ratio": .string("custom"), "aspect_ratio.width": .int(1120), "aspect_ratio.height": .int(608)]],
        ["video": ["width": .int(640), "height": .int(352)], "upscale": [:]],
    ]) func anOlderTakesFrameIsRestoredExactly(_ nodes: [String: [String: JSONValue]]) throws {
        defer { clean() }
        var graph: JSONObject = [:]
        for (node, values) in nodes {
            var inputs: JSONObject = [:]
            for (name, value) in values {
                inputs[name] = value
            }
            graph[node] = .object(["inputs": .object(inputs)])
        }
        var request = TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 22, graph: graph)
        request.renderModel = nodes["video"] == nil ? .h3 : .ltx25
        var shot = scene.shots[0], plan = ShotPlan()
        shot.setRenderModel(request.renderModel ?? .h3)
        #expect(ShotFrame.restore(from: request, to: &shot, plan: &plan))
        #expect(shot.canvas.isValid)
        #expect(try ShotFrame(shot: shot, plan: plan).resolution() == ShotFrame.resolution(for: request))
    }
}
