import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Production render input identity")
struct ShotInputReplayTests {
    @Test func assembledSetStagesAtTheReferenceSocketAndNumbersItsOwnMedia() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let cast = project.newAsset(name: "Cast", role: .character)
        try project.storeAsset(cast)
        let scene = try project.createScene(named: "Hall")
        let folder = ReferenceAssetCatalog.folder(inProject: root).appendingPathComponent("bundles")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("cast.references.safetensors")
        let set = """
        {"format":"bexplains.references","name":"cast","references":{"target":"h3_video","groups":[
          {"name":"Reader","role":"character","role_id":1,"subject_id":1,"entries":[{"kind":"image"},{"kind":"audio"}]}
        ]}}
        """
        let tensor = SafetensorsTensor(dtype: "U8", shape: [1], data: Data([1]))
        try SafetensorsFile(metadata: ["bexplains_references": set], tensors: ["image": tensor])
            .serialized().write(to: file)
        let listed = try #require(project.referenceSets().first)
        #expect(listed.url.standardizedFileURL.path == file.resolvingSymlinksInPath().standardizedFileURL.path)
        let route = try ShotRoute(
            slug: cast.slug,
            method: .reference,
            setPath: ComputeJobRequest.relative(file, within: root)
        )
        var plan = ShotPlan(routes: [route])
        let context = try project.renderContext(scene: scene, shot: scene.shots[0], plan: plan)
        #expect(context.references?.allValidNativeTags == ["<Picture 1>", "<Audio 1>", "<Subject 1>"])
        let inputs = try project.freezeRoutes(plan.routes, adapterFolder: { _ in throw CancellationError() })
        #expect(inputs.map(\.role) == ["refpack"])
        var shot = scene.shots[0]
        shot.prompt = ShotPrompt(text: "The reader enters.", sceneRevision: scene.revision, writtenBy: "test")
        let request = try plan.request(for: shot, id: UUID(), seed: 2, inputs: inputs, graph: .bundled())
        #expect(request.controls["192.item_1"]?.stringValue == "refpack: " + file.lastPathComponent)
        #expect(request.controls["41.unet_name"]?.stringValue == ShotPlan.referenceCheckpoint)
        let plain = try ShotPlan().request(for: shot, id: UUID(), seed: 2, inputs: [], graph: .bundled())
        #expect(plain.controls["41.unet_name"]?.stringValue == "minimax_h3_fl2va_pruned_bf16.safetensors")
        plan.routes.append(ShotRoute(slug: "another", method: .reference, pictureID: UUID()))
        #expect(project.routeIssues(
            scene: scene,
            shot: shot,
            plan: plan,
            adapterFolder: { _ in throw CancellationError() }
        )
        .contains { $0.contains("set numbers its own pictures") })
    }

    @Test func knownOutputOnPersistentDiskUsesOnlyTheOriginalAgentsFileRoute() async throws {
        let origin = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: origin) }
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        let destination = origin.appendingPathComponent("saved.mov")
        let body = Data("saved movie".utf8)
        let downloader = FakeDownloader(["comfy-output": body])
        let agent = try PodAgentClient(
            baseURL: #require(URL(string: "https://original-agent.invalid")), token: "fixture",
            transport: GPUTransport(), downloader: downloader
        )
        let output = CockpitComfyMovie(filename: "image + audio.mov", subfolder: "shot/one", type: "output")
        try await agent.downloadComfyOutput(output, to: destination)
        let requests = await downloader.requests
        #expect(requests.count == 1)
        let request = try #require(requests.first)
        let url = try #require(request.url)
        #expect(url.host == "original-agent.invalid" && url.path == "/comfy-output")
        #expect(url.absoluteString.contains("%2B"))
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer fixture")
        #expect(try Data(contentsOf: destination) == body)
    }

    @MainActor @Test func replayRestoresPictureAndExactRetrievedRunWeightAfterBothChange() throws {
        let root = temporaryTestDirectory(), adapter = temporaryTestDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: adapter)
        }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Station")
        var shot = scene.shots[0]
        shot.prompt = ShotPrompt(text: "A reader waits.", sceneRevision: scene.revision, writtenBy: "test")
        var reader = project.newAsset(name: "Reader", role: .character)
        let adapterID = UUID()
        reader.adapterID = adapterID
        try project.storeAsset(reader)
        var room = project.newAsset(name: "Station", role: .location)
        let picture = ProductionPicture(id: UUID(), name: "Plate", original: "plate.png")
        let source = root.appendingPathComponent(picture.original)
        try Data("original plate".utf8).write(to: source)
        room.pictures = [picture]
        try project.storeAsset(room)
        let manager = FileManager.default
        let name = "weights.safetensors"
        var history = ProjectTrainingRecord()
        for runID in ["chosen", "newer"] {
            let folder = adapter.appendingPathComponent("results/\(runID)")
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            let checkpoint = folder.appendingPathComponent(name)
            try Data(runID.utf8).write(to: checkpoint)
            let file = try RunFile(path: name, size: runID.utf8.count, sha256: RunArtifacts.sha256(of: checkpoint))
            history.runs.append(TrainingRun(
                runID: runID, trainer: "aitoolkit", datasetRepo: "fixture", datasetContainsVideo: false,
                paramsJSON: JSONValue.object(["base_model": .string(GPUWorkspace.h3BaseModel)]).pythonDumpsData(),
                volumeID: "test", startedAt: Date(), updatedAt: Date(), checkpoints: [file], localFolder: folder.path,
                podSpendAtStart: 0
            ))
        }
        try history.save(to: adapter)
        let routes = [
            ShotRoute(slug: reader.slug, method: .adapter, strength: 0.6, runID: "chosen", checkpoint: name),
            ShotRoute(slug: room.slug, method: .reference, pictureID: picture.id),
        ]
        let inputs = try project.freezeRoutes(routes, adapterFolder: { id in
            #expect(id == adapterID)
            return adapter
        })
        #expect(inputs[0].sourceID == "\(adapterID)/chosen/\(name)")
        #expect(inputs[0].checkpointVerified == true)
        let originalID = UUID()
        let request = try ShotPlan(routes: routes)
            .request(for: shot, id: originalID, seed: 114, inputs: inputs, graph: .bundled())
        var original = TakeRecord(
            takeID: originalID,
            shotID: shot.id,
            sceneRevision: scene.revision,
            request: request,
            inputs: inputs
        )
        original.request.submittedPath = "submitted.json"
        original.inputs[0].stagedName = "original-staged-model"
        try Data("new weight".utf8).write(to: adapter.appendingPathComponent("results/chosen/\(name)"))
        #expect(throws: StudioError.self) { try project.freezeRoutes(routes, adapterFolder: { _ in adapter }) }
        try Data("new plate".utf8).write(to: source)
        let replay = try project.replay(original)
        #expect(replay.id != original.id)
        #expect(replay.parentTakeID == original.id)
        #expect(replay.request.seed == 114)
        #expect(replay.request.controls["15.run_name"]?.stringValue == replay.id.uuidString)
        #expect(replay.inputs.map(\.digest) == inputs.map(\.digest))
        #expect(replay.request.submittedPath == nil && replay.inputs[0].stagedName == nil)
        #expect(try replay.inputs.map { try Data(contentsOf: root.appendingPathComponent($0.retainedPath)) }
            == [Data("chosen".utf8), Data("original plate".utf8)])
        try Data("damaged".utf8).write(to: root.appendingPathComponent(inputs[0].retainedPath))
        #expect(throws: StudioError.self) { try project.replay(original) }
        try manager.removeItem(at: adapter.appendingPathComponent("results/chosen/\(name)"))
        #expect(throws: StudioError.self) { try project.freezeRoutes(routes, adapterFolder: { _ in adapter }) }
    }
}
