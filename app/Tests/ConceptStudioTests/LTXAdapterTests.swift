import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct LTXAdapterTests {
    @Test func onlyRetrievedLTX25DevCheckpointsFreezeAgainstTheDistilledModel() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Adapter")
        var asset = project.newAsset(name: "Reader", role: .character)
        asset.adapterID = UUID()
        try project.storeAsset(asset)
        let folder = root.appendingPathComponent("results/reader")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("reader.safetensors")
        let bytes = try HubArtifactImportTests.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
        ])
        try bytes.write(to: file)
        let weight = try RunFile(path: file.lastPathComponent, size: bytes.count, sha256: RunArtifacts.sha256(of: file))
        var history = ProjectTrainingRecord()
        history.runs = [TrainingRun(
            runID: "reader", trainer: "ltx", datasetRepo: "fixture", datasetContainsVideo: false,
            paramsJSON: JSONValue.object(["base_model": .string("Lightricks/LTX-2.5")]).pythonDumpsData(),
            volumeID: "fixture", startedAt: Date(), updatedAt: Date(), checkpoints: [weight], localFolder: folder.path,
            podSpendAtStart: 0
        )]
        try history.save(to: root)
        #expect(ShotPlan.checkpoints(in: root).isEmpty)
        #expect(ShotPlan.checkpoints(in: root, model: .ltx25)["reader"] == [file.lastPathComponent])
        let route = ShotRoute(
            slug: asset.slug, method: .adapter, strength: 0.65, runID: "reader", checkpoint: file.lastPathComponent
        )
        var plan = ShotPlan(writtenShot: "A reader turns the page.")
        plan.routes = [route]
        let take = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()
        ) { _ in root }
        #expect(take.inputs.first?.digest == weight.sha256)
        #expect(take.inputs.first?.checkpointVerified == true)
        #expect(take.request.controls["adapter0.strength_model"] == .double(0.65))
        #expect(take.request.controls["model.unet_name"]?.stringValue?.contains("distilled") == true)
        // Two cast roles use the same verified file with different strengths. Stage it once, preserving order.
        var second = project.newAsset(name: "Listener", role: .character)
        second.adapterID = asset.adapterID
        try project.storeAsset(second)
        var listener = route
        listener.slug = second.slug
        listener.strength = 0.85
        plan.routes.append(listener)
        plan.ltxDraftOnly = true
        var draft = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled()
        ) { _ in root }
        let review = try LTXKeyReview(take: draft, sceneID: scene.id, plan: plan, directory: root)
        #expect(review.needsTransferReview && review.images.isEmpty)
        await #expect(throws: StudioError.self) {
            try await ServerlessPost(take: draft, project: project) { nil }
        }
        let transfer = try await ServerlessPost(take: draft, project: project) { "artist" }
        #expect(transfer.destination?.id == "artist/conceptstudio-takes")
        #expect(transfer.media.count == 2 && transfer.media.allSatisfy(\.onHub))
        let hub = RefPackTestHub()
        let reader = RenderHub(token: "read", transport: hub)
        let pins = try await transfer.pin(hub: reader) { HubClient(token: "write", transport: hub) }
        #expect(pins.count == 1 && hub.uploads == 1)
        let input = try draft.ltxPayload(in: root, pins: pins)
        let payload = try await draft.pinLTXIdentity(input, hub: reader, pins: pins)
        let adapters = try #require(payload["adapters"]?.arrayValue)
        #expect(adapters.count == 2 && adapters.first == adapters.last && payload["adapter"] == nil)
        #expect(adapters.first?.objectValue?["url"]?.stringValue?.contains("/datasets/artist/") == true)
        let graph = try H3CockpitGraph.Draft(#require(payload["graph"]?.objectValue))
        #expect(graph.input("adapter0", "strength_model") == .double(0.65))
        #expect(graph.input("adapter1", "strength_model") == .double(0.85))
        #expect(graph.input("adapter1", "model") == .array([.string("adapter0"), .int(0)]))
        let client = RunPodServerless(key: "offline", transport: hub, render: .ltx25)
        try RunPodServerlessTests.validateWithWorker(
            JSONValue.object(client.submission(payload)).pythonDumpsData(), in: root
        )
        var changed = draft
        changed.inputs.reverse()
        #expect(throws: StudioError.self) { try changed.ltxPayload(in: root, pins: pins) }
        try Data("changed".utf8).write(to: file)
        #expect(throws: StudioError.self) { try project.freezeRoutes([route], model: .ltx25) { _ in root } }
    }
}
