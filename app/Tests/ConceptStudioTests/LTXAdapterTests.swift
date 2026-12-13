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
        let bytes = Data("fixture".utf8)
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
        try Data("changed".utf8).write(to: file)
        #expect(throws: StudioError.self) { try project.freezeRoutes([route], model: .ltx25) { _ in root } }
    }
}
