import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Full scene") @MainActor
struct SolarRendererTests {
    @Test func workerTagsIdentifyPinnedImages() throws {
        for route in [ServerlessRenderRoute.performance, .reframe, .solar(.economy), .solar(.faster)] {
            let parts = try route.image().components(separatedBy: "@sha256:")
            try #require(parts.count == 2 && parts[1].count == 64)
            #expect(parts[0].hasSuffix("-" + parts[1].prefix(12)))
        }
    }

    @Test(arguments: [124, 158, 362, 719, 1433])
    func request(frames: Int) throws {
        var shot = PrevisScene.make(
            id: "scene", name: "Test", takeID: "block", shotID: "shot", cameraMarkID: "camera"
        ).shots[0]
        shot.frameCount = frames
        shot.canvas = ShotCanvas(width: 896, height: 512)
        var plan = ShotPlan()
        plan.fullScene = true
        #expect(!plan.usesSolar)
        plan.branches.insert(.controlVideo)
        plan.serverlessQuality = frames == 158 ? .maximum : .automatic
        let mode: SolarMode = frames == 158 ? .faster : .economy
        let route = ServerlessRenderRoute(model: shot.model, plan: plan)
        #expect(route == .solar(mode))
        #expect(route.environment["SOLAR_MODE"] == .string("fused-int8"))
        #expect(route.repo == "RationallyPrime/h3-solar-short-fused-int8")
        #expect(route.rawValue.hasSuffix("-v2"))
        #expect(try route.image().contains("studio-quant-"))
        #expect(try route.image().contains("@sha256:"))
        if frames > 158 {
            #expect(throws: StudioError.self) { try plan.solarRequest(shot, seed: 49, text: "They meet.") }
            return
        }
        let role = H3CockpitGraph.Branch.controlVideo.rawValue
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("test.mp4")
        try Data("test".utf8).write(to: movie)
        let input = try TakeInput(
            role: role, slot: role, socket: .init(node: "100", input: "video"), digest: RunArtifacts.sha256(of: movie),
            retainedPath: "test.mp4"
        )
        let request = try plan.solarRequest(shot, seed: 49, text: "They meet.\n[Shot 1] A winter courtyard.")
        let encoded = try JSONEncoder().encode(request)
        var take = try TakeRecord(
            takeID: UUID(), shotID: shot.id, sceneRevision: 0,
            request: JSONDecoder().decode(TakeRequest.self, from: encoded), inputs: [input]
        )
        #expect(try take.serverlessVariant == route)
        let payload = try take.solarPayload(directory: root, transfers: [:])
        #expect(payload["graph"]?.objectValue?["frames"] == .int(frames))
        #expect(payload["assets"]?.objectValue?["structure.mp4"]?.objectValue?["bytes"] == .int(4))
        #expect(route.pool == (mode == .economy ? "ADA_32_PRO" : "BLACKWELL_96"))
        #expect(throws: StudioError.self) { try mode.validate([:]) }
        try Data("changed".utf8).write(to: movie)
        #expect(throws: StudioError.self) { try take.solarPayload(directory: root, transfers: [:]) }
        plan.setSource(.blockout, for: .last)
        #expect(plan.solarIssue(for: shot) != nil)
    }

    @Test func switchingToLTXIgnoresFullScene() throws {
        let scene = PrevisScene.make(id: "s", name: "Set", takeID: "t", shotID: "shot", cameraMarkID: "camera")
        var shot = scene.shots[0]
        var plan = ShotPlan()
        plan.branches.insert(.controlVideo)
        plan.fullScene = true
        shot.setRenderModel(.ltx25)
        try plan.requireSolarBlocking(shot, in: scene)
        #expect(plan.recipeDescription(for: shot).hasPrefix("LTX"))
        #expect(ServerlessRenderRoute(model: shot.model, plan: plan) == .ltx25)
    }

    @Test func soundMakesNewTake() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Sound")
        let shot = try #require(scene.shots.first)
        var movie = try await ProductionMovieFixture.deliver(
            in: project,
            sceneID: scene.id,
            shotID: shot.id,
            frames: 124
        )
        let still = root.appendingPathComponent("first.png")
        try Data("retained".utf8).write(to: still)
        movie.inputs = try [TakeInput(
            role: "startFrame", slot: ShotFrameEndpoint.first.branch.rawValue,
            digest: RunArtifacts.sha256(of: still), retainedPath: "first.png"
        )]
        var plan = ShotPlan()
        plan.branches.insert(.controlVideo)
        plan.fullScene = true
        plan.setSource(.picture("first.png"), for: .first)
        movie.setup = try TakeSetup(shot: shot, blocking: #require(scene.blocking.first), plan: plan)
        movie.request.solar = SolarShot(canvas: shot.canvas, mode: .economy)
        movie.execution.modelRevisions = ["test/renderer": "revision"]
        try project.saveTake(movie, sceneID: scene.id)
        let sound = root.appendingPathComponent("impact.wav")
        try TakeSound.cup(at: sound)
        let mixed = try await project.addSound(to: movie, sceneID: scene.id, sounds: [
            TakeSound(label: "Cup", source: sound, frame: 12),
            TakeSound(label: "Cup", source: sound, frame: 118, gain: 0.3),
        ])
        #expect(mixed.canReuseSettings)
        let draft = try project.draft(from: mixed, named: "Again", in: scene) { _ in root }
        #expect(draft.plan.usesSolar)
        #expect(draft.plan.source(for: .first) == .picture("first.png"))
        var edit = SceneEdit()
        edit.append(shotID: shot.id)
        edit.chosenTakeByShot[shot.id] = mixed.id.uuidString
        let report = project.deliveryProvenance(scene: scene, edit: edit)
        #expect(report.placements.first?.variant == "Sound mix")
        #expect(report.enginesUsed.first?.variants == ["Ref2VA · SolarRenderer INT8"])
        #expect(report.enginesUsed.first?.hasUnrecordedRevision == false)
        #expect(mixed.parentTakeID == movie.id)
        #expect(mixed.completedMovie?.media?.audioTracks == 1)
        #expect(mixed.completedMovie?.media?.frameCount == 124)
        #expect(mixed.cost.gpuCost == 0)
        #expect(try project.take(sceneID: scene.id, shotID: shot.id, id: movie.id).completedMovie?.media?
            .audioTracks == 0)
    }
}
