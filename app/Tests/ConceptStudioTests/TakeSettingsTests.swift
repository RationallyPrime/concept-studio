import ConceptCore
@testable import ConceptStudio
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

    init() throws {
        session = StudioSession(
            preferences: defaults.defaults, secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: root)
        try project.storeAsset(project.newAsset(name: "Ava", role: .character))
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
        var plan = ShotPlan(writtenShot: "Ava looks up.", routes: [.init(slug: "ava", method: .textOnly)])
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
        #expect(plan.routes == take.request.routes)
        #expect(plan.controls[ShotPlan.steps.fieldID] == .int(12))
        guard case let .picture(path) = plan.source(for: .first) else { Issue.record("No opening picture"); return }
        let sent = try #require(take.inputs.first { $0.slot == ShotFrameEndpoint.first.branch.rawValue })
        #expect(path == sent.retainedPath)

        // It is a draft: nothing queued, no take, and one undo removes it.
        #expect(session.compute.jobs.records.isEmpty && !session.busy)
        #expect(try project.takes(sceneID: scene.id, shotID: draft.id).isEmpty)
        #expect(try project.plan(sceneID: scene.id, shot: original).writtenShot == "Ava leaves.")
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
        session.useSettings(of: take, in: scene.id)
        let notice = try #require(session.errorMessage)
        #expect(notice.contains("Both come from \(scene.shots[0].name) as it is now"))
        #expect(notice.contains("First frame: the original picture is missing"))
        #expect(notice.contains("old-coat"))
        let draft = try #require(store.currentShot)
        let plan = try #require(session.production).plan(sceneID: scene.id, shot: draft, scene: store.currentScene)
        #expect(plan.source(for: .first) == .none && plan.fixedSeed == take.request.seed)
        #expect(plan.controls[ShotPlan.steps.fieldID] == .int(12))
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func anActorWhoLeftTheSceneIsReportedInsteadOfBreakingIt() async throws {
        defer { clean() }
        let take = try await freeze()
        try store.perform(.deleteEntities(["ava"]))
        session.useSettings(of: take, in: scene.id)
        #expect(session.errorMessage?.contains("no longer in the scene") == true)
        let draft = try #require(store.currentShot)
        #expect(store.currentScene?.blocking.first { $0.id == draft.blockingTakeID }?.tracks.isEmpty == true)
        try store.flush()
        #expect(try ProductionProject.open(at: root).brokenScenes.isEmpty)
    }
}
