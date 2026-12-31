import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@MainActor
extension H3StillServerlessTests {
    private static let commit = ServerlessRenderRoute.h3Image.revision

    /// A small LoRA on one layer the H3 models share. `tag` makes the bytes differ.
    private func adapterBytes(base: String? = "minimax_h3_image", tag: String) throws -> Data {
        var metadata = ["name": tag]
        metadata["ss_base_model_version"] = base
        return try SafetensorsFile(metadata: metadata, tensors: HubArtifactImportTests.pair(
            "diffusion_model.blocks.0.attn.qkv_proj", input: 5376, output: 21504
        )).serialized()
    }

    @discardableResult
    private func importAdapter(
        _ bytes: Data, as variant: HubAdapterVariant, trigger: String = "", named name: String,
        role: ReferenceAssetRole = .character, in project: inout ProductionProject
    ) throws -> (asset: ProductionAsset, adapter: HubImportedAdapter) {
        let file = project.directory.appendingPathComponent("\(name)-\(variant.rawValue).safetensors")
        try bytes.write(to: file)
        let source = try HubArtifactOrigin(
            kind: .model, repo: "artist/\(name.lowercased())", commit: Self.commit,
            path: file.lastPathComponent, sha256: RunArtifacts.sha256(of: file)
        )
        let adapter = HubImportedAdapter(id: UUID(), source: source, variant: variant, trigger: trigger)
        try adapter.install(file, into: project.directory)
        var asset = project.assets.first { $0.name == name } ?? project.newAsset(name: name, role: role)
        asset.importedAdapters = asset.hubAdapters + [adapter]
        try project.storeAsset(asset)
        return (asset, adapter)
    }

    private func still(_ routes: [ShotRoute], _ prompt: String = "Nora waits by the window.") -> StillDraft {
        StillDraft(prompt: prompt, width: 64, height: 64, routes: routes, count: 1)
    }

    /// Both ends rebuild the graph and compare. Ask the worker's own check about the app's request.
    private func checkWithWorker(_ payload: JSONObject, in folder: URL) throws {
        let file = folder.appendingPathComponent("submission.json")
        try JSONValue.object(payload).pythonDumpsData().write(to: file)
        var repo = URL(fileURLWithPath: #filePath)
        for _ in 0 ..< 4 {
            repo.deleteLastPathComponent()
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = ["python3", "-c", """
        import json, sys
        from pathlib import Path
        import still_serverless as worker
        job = json.loads(Path(sys.argv[1]).read_bytes())
        spec = worker.validate_graph(job['graph'])
        assert spec['adapters']
        assert set(worker._adapter_downloads(spec['adapters'], job['assets'])) == {
            Path(name).stem for name in spec['adapters']
        }
        """, file.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    @Test func adaptersReachTheWorkerInOrderWithTheirRevisionAndStrengthAndRepeatTheSame() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire)
        defer { f.cleanup() }
        var project = f.project
        let faceBytes = try adapterBytes(tag: "face")
        let lookBytes = try adapterBytes(base: nil, tag: "look")
        let face = try importAdapter(faceBytes, as: .h3Image, trigger: "n0ra", named: "Nora", in: &project)
        let look = try importAdapter(lookBytes, as: .h3Image, named: "Grain", role: .style, in: &project)
        await wire.registerHubBlob(
            path: face.adapter.source.path, data: faceBytes, sha256: face.adapter.source.sha256
        )
        await wire.registerHubBlob(
            path: look.adapter.source.path, data: lookBytes, sha256: look.adapter.source.sha256
        )
        let draft = still([
            ShotRoute(slug: face.asset.slug, method: .adapter, strength: 0.8, importedAdapterID: face.adapter.id),
            ShotRoute(slug: look.asset.slug, method: .adapter, strength: 1, importedAdapterID: look.adapter.id),
        ])
        let batch = try draft.freeze(in: project, quote: nil, serverless: true)
        #expect(batch.prompt == "Nora is n0ra.\nNora waits by the window.")

        // The released worker would refuse the graph, so nothing may leave until it is replaced.
        await #expect(throws: StudioError.self) {
            try await f.session.submitServerlessStills(
                batch, in: project, token: "hf_read_test", hubTransport: wire, loadsAdapters: false
            )
        }
        // Without a read token the worker can't open the files.
        await #expect(throws: StudioError.self) {
            try await f.session.submitServerlessStills(
                batch, in: project, token: "", hubTransport: wire, loadsAdapters: true
            )
        }
        #expect(await wire.runBodies.isEmpty)
        #expect(f.session.compute.jobs.records.isEmpty)

        let png = try makePNG(red: 90)
        await wire.setStreamPages(makeStillStream(batchID: batch.id, pngs: [png]))
        try await f.session.submitServerlessStills(
            batch, in: project, token: "hf_read_test", hubTransport: wire, loadsAdapters: true
        )
        let first = try #require(await wire.runBodies.first?["input"]?.objectValue)
        let graph = try H3CockpitGraph.Draft(#require(first["graph"]?.objectValue))
        #expect(graph.input("adapter0", "strength_model") == .double(0.8))
        #expect(graph.input("adapter1", "model") == .array([.string("adapter0"), .int(0)]))
        #expect(graph.input("sample0", "model") == .array([.string("adapter1"), .int(0)]))
        let name = "conceptstudio/\(face.adapter.source.sha256).safetensors"
        #expect(graph.input("adapter0", "lora_name") == .string(name))
        #expect(first["assets"]?.objectValue?[name]?.objectValue?["url"]?
            .stringValue == "https://huggingface.co/artist/nora/resolve/\(Self.commit)/\(face.adapter.source.path)")
        try checkWithWorker(first, in: project.directory)

        let saved = try project.stillBatch(batch.id)
        #expect(saved.pictures.count == 1)
        #expect(saved.adapters?.map(\.strength) == [0.8, 1])
        #expect(saved.adapters?.map(\.hubSources) == [[face.adapter.source], [look.adapter.source]])

        // Deleting the adapter from the cast must not change what a repeat or an edit uses.
        var asset = face.asset
        asset.importedAdapters = []
        try project.storeAsset(asset)
        let again = try saved.repeated(in: project)
        #expect(again.adapters == saved.adapters && again.prompt == saved.prompt && again.seeds != saved.seeds)
        let edit = try StillDraft(
            prompt: "Close the curtain.", width: 64, height: 64, original: saved.pictures[0], count: 1
        ).freeze(in: project, quote: nil, serverless: true)
        #expect(edit.adapters == saved.adapters && edit.prompt == "Close the curtain.")
    }

    @Test func adaptersForAnotherModelAreRefusedInBothDirections() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let video = try importAdapter(
            adapterBytes(base: "minimax_h3", tag: "v"), as: .fl2va, named: "Nora", in: &project
        )
        let image = try importAdapter(adapterBytes(tag: "i"), as: .h3Image, named: "Nora", in: &project)
        func route(_ adapter: HubImportedAdapter) -> ShotRoute {
            ShotRoute(slug: video.asset.slug, method: .adapter, importedAdapterID: adapter.id)
        }
        #expect {
            try still([route(video.adapter)]).freeze(in: project, quote: nil, serverless: true)
        } throws: {
            $0.localizedDescription.contains("is for H3 (FL2VA). Choose an H3 Image adapter or RefPack for Nora.")
        }
        let shot = project.routeIssue(for: route(image.adapter)) { _ in throw CancellationError() }
        #expect(shot?.contains("is for H3 Image. Choose an H3 adapter or RefPack for Nora.") == true)
        // Casting picks a default itself. It must not pick the picture adapter for a video shot.
        #expect(project.defaultRoute(for: video.asset.slug).importedAdapterID == video.adapter.id)
        for strength in [-0.1, 100.5, .infinity] {
            var wrong = route(image.adapter)
            wrong.strength = strength
            #expect(throws: StudioError.self) {
                try still([wrong]).freeze(in: project, quote: nil, serverless: true)
            }
        }
    }

    @Test func aTrainedCheckpointIsCheckedAgainstTheModelBeforeItIsSent() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var asset = project.newAsset(name: "Nora", role: .character)
        asset.adapterID = UUID()
        try project.storeAsset(asset)
        let training = try StillTraining(
            folders: [#require(asset.adapterID): root], triggers: [#require(asset.adapterID): ["n0ra"]]
        )
        func freeze(_ bytes: Data, model: String) throws -> StillBatch {
            let folder = root.appendingPathComponent("results/run")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let file = folder.appendingPathComponent("nora_000001000.safetensors")
            try bytes.write(to: file)
            let row = try #require(ModelTable.shared.models.first { $0.id == model })
            var record = ProjectTrainingRecord()
            record.runs = try [TrainingRun(
                runID: "run", trainer: row.trainer, datasetRepo: "fixture", datasetContainsVideo: false,
                paramsJSON: JSONValue.object(["base_model": .string(row.modelRef)]).pythonDumpsData(),
                volumeID: "fixture", startedAt: Date(), updatedAt: Date(), checkpoints: [RunFile(
                    path: file.lastPathComponent, size: bytes.count, sha256: RunArtifacts.sha256(of: file)
                )], localFolder: folder.path, podSpendAtStart: 0
            )]
            try record.save(to: root)
            let route = ShotRoute(
                slug: asset.slug, method: .adapter, strength: 0.9, runID: "run", checkpoint: file.lastPathComponent
            )
            return try still([route]).freeze(in: project, quote: nil, serverless: true, training: training)
        }
        let good = try freeze(adapterBytes(tag: "good"), model: "minimax-h3-image")
        #expect(good.adapters?.first?.checkpointVerified == true && good.localAdapters.count == 1)
        #expect(good.prompt.hasPrefix("Nora is n0ra."))
        // The same checkpoint from a video run, and a file whose AdaLN half doesn't fit the pruned model.
        #expect(throws: StudioError.self) { try freeze(adapterBytes(tag: "good"), model: "minimax-h3") }
        let full = try SafetensorsFile(metadata: [:], tensors: HubArtifactImportTests.pair(
            "diffusion_model.blocks.0.attn.qkv_proj", input: 5376, output: 21504
        ).merging(HubArtifactImportTests.pair(
            "diffusion_model.blocks.0.adaln_proj.linear", input: 2688, output: 96768
        )) { first, _ in first }).serialized()
        #expect { try freeze(full, model: "minimax-h3-image") } throws: {
            $0.localizedDescription.contains("2688-wide")
        }
    }

    @Test func anAdapterOnlyOnThisMacLeavesItOnlyAfterApproval() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire)
        defer { f.cleanup() }
        var project = f.project
        let nora = try importAdapter(adapterBytes(tag: "n"), as: .h3Image, named: "Nora", in: &project)
        var batch = try still([
            ShotRoute(slug: nora.asset.slug, method: .adapter, importedAdapterID: nora.adapter.id),
        ]).freeze(in: project, quote: nil, serverless: true)
        // A checkpoint trained here and never published has no Hugging Face source.
        batch.adapters?[0].hubSources = nil
        let secrets = HuggingFaceTestSecrets(["huggingface": "saved-manual"])
        f.session.huggingFace = huggingFaceTestConnection(secrets, HuggingFaceAuthFixture())
        let waiting = Task {
            try await f.session.submitServerlessStills(
                batch, in: project, token: "hf_read_test", hubTransport: wire, loadsAdapters: true
            )
        }
        defer { waiting.cancel() }
        try #require(await eventually { f.session.pendingPrompt != nil })
        let prompt = try #require(f.session.pendingPrompt)
        #expect(prompt.message.contains("Nora’s adapter") && prompt.message.contains("manual-user/conceptstudio-takes"))
        f.session.answer(prompt, .cancel)
        await #expect(throws: CancellationError.self) { try await waiting.value }
        #expect(await wire.runBodies.isEmpty)
        #expect(f.session.compute.jobs.records.isEmpty)
    }

    @Test func aPictureWithAnAdapterGivesTheShotOnlyItsRefPacks() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Window")
        let nora = try importAdapter(adapterBytes(tag: "n"), as: .h3Image, trigger: "n0ra", named: "Nora", in: &project)
        let coat = project.newAsset(name: "Coat", role: .outfit)
        try project.storeAsset(coat)
        _ = try writeTestRefPackBuild(
            in: root, slug: coat.slug, name: coat.name, role: .outfit, buildID: "one", imageCount: 1
        )
        var batch = try still([
            ShotRoute(slug: nora.asset.slug, method: .adapter, importedAdapterID: nora.adapter.id),
            ShotRoute(slug: coat.slug, buildID: "one", wornBy: nora.asset.slug),
        ]).freeze(in: project, quote: nil, serverless: true)
        // Nora has no pictures in the scene, so the outfit names her by her trigger word.
        #expect(batch.prompt.contains("n0ra wears the outfit in <Picture 1>."))
        #expect(batch.adapters?.count == 1 && batch.input?.role == "refpack")
        let output = CockpitComfyMovie(filename: "still-\(batch.id.uuidString)_1.png", subfolder: "", type: "output")
        let png = try makePNG(red: 30)
        try await batch.collect(files: [output], in: project) { _, url in try png.write(to: url) }
        try project.saveStills(batch)
        let shot = try #require(scene.shots.first)
        try project.setFirstFrame(batch.pictures[0], scene: scene, shot: shot, reuseCast: true)
        let plan = try project.plan(sceneID: scene.id, shot: shot)
        #expect(plan.routes == [ShotRoute(slug: coat.slug, buildID: "one")])
    }

    @Test func theSheetOffersOnlyAdaptersThatFitAndSaysWhatItWillSend() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire)
        defer { f.cleanup() }
        var project = f.project
        try importAdapter(adapterBytes(tag: "n"), as: .h3Image, trigger: "n0ra", named: "Nora", in: &project)
        try importAdapter(adapterBytes(base: nil, tag: "r"), as: .ref2va, named: "Ravi", in: &project)
        f.session.production = project
        try f.session.secrets.save("hf_read_test", account: f.session.gpu.renderTokenKey)
        var sent: [StillBatch] = []
        let controls = ShotControls(content: StillSheet(
            session: f.session, project: project, submitServerless: { batch, _, _ in sent.append(batch) },
            hubTransport: wire
        ).environment(\.stillWorkerLoadsAdapters, true))
        defer { controls.close() }
        try await controls.requireText("Its adapter is for H3 (Ref2VA) and can’t make H3 Image pictures.")
        try await controls.press("Nora")
        try await controls.write("Nora waits by the window.", in: "Picture direction")
        f.session.stillDraft.count = 1
        f.session.stillDraft.routes[0].strength = 0.7
        try await controls.press("Review inputs and price…")
        await f.session.editTask?.value
        try await controls.requireText("Nora’s adapter at strength \(0.7.formatted())")
        try await controls.requireText("The worker reads adapters from Hugging Face with your read token.")
        try #require(await eventually { controls.isEnabled("Make one picture") })
        #expect(sent.isEmpty)
        try await controls.press("Make one picture")
        await f.session.task?.value
        #expect(sent.first?.adapters?.first?.strength == 0.7)
    }

    @Test func untilTheWorkerIsReadyTheSheetAsksForARefPack() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire)
        defer { f.cleanup() }
        var project = f.project
        try importAdapter(adapterBytes(tag: "n"), as: .h3Image, named: "Nora", in: &project)
        try importAdapter(adapterBytes(base: nil, tag: "r"), as: .ref2va, named: "Ravi", in: &project)
        f.session.production = project
        let controls = ShotControls(content: StillSheet(
            session: f.session, project: project, submitServerless: { _, _, _ in }, hubTransport: wire
        ).environment(\.stillWorkerLoadsAdapters, false))
        defer { controls.close() }
        try await controls.requireText("Studio’s pictures can’t use H3 Image adapters yet. Build a visual RefPack.")
        // Naming the model of Ravi's adapter would suggest that one for H3 Image would do.
        try await controls.requireText("Needs a visual RefPack.")
        #expect(!controls.isEnabled("Nora") && !controls.isEnabled("Ravi"))
    }

    @Test(arguments: [false, true]) func castAndWorldCallsAnAdapterReadyOnlyWhenItCanBeUsed(ready: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root.appendingPathComponent("film"))
        let nora = try importAdapter(adapterBytes(tag: "n"), as: .h3Image, named: "Nora", in: &project).asset
        let folder = root.appendingPathComponent("training")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("concepts: []\n".utf8).write(to: ProjectFolderKind.adapter.recordURL(in: folder))
        let row = try #require(ModelTable.shared.models.first { $0.id == "minimax-h3-image" })
        var record = ProjectTrainingRecord()
        record.runs = [TrainingRun(
            runID: "run", trainer: row.trainer, datasetRepo: "fixture", datasetContainsVideo: false,
            paramsJSON: JSONValue.object(["base_model": .string(row.modelRef)]).pythonDumpsData(),
            volumeID: "fixture", startedAt: Date(), updatedAt: Date(), result: TrainingResult(
                runID: "run", outputRepo: "artist/ravi", destination: .hub, volumeID: "fixture",
                state: .pushed(repo: "artist/ravi")
            ), podSpendAtStart: 0
        )]
        try record.save(to: folder)
        let session = makeTestSession()
        var ravi = project.newAsset(name: "Ravi", role: .character)
        ravi.adapterID = try session.adapterLibrary.register(folder).id
        try project.storeAsset(ravi)
        session.production = project

        #expect(AdapterModel.status(of: nora, loadsAdapters: ready)
            == (ready ? "Imported adapter ready" : "Adapter can’t be used yet"))
        #expect(AdapterModel.status(of: record, loadsAdapters: ready)
            == (ready ? "Adapter ready" : "Adapter can’t be used yet"))
        // An adapter for shots beside it can be used.
        let both = try importAdapter(adapterBytes(base: nil, tag: "r"), as: .ref2va, named: "Nora", in: &project).asset
        #expect(AdapterModel.status(of: both, loadsAdapters: ready) == "Imported adapter ready")

        let limit = "Studio’s pictures can’t use H3 Image adapters yet."
        for asset in [nora, ravi] {
            session.castSelection = asset.id
            let controls = ShotControls(content: CastWorldView(session: session)
                .environment(\.stillWorkerLoadsAdapters, ready))
            defer { controls.close() }
            try await controls.requireText(asset.id == nora.id
                ? "Nora-h3-image.safetensors · H3 Image" : ready ? "Usable in any project" : limit)
            #expect(controls.containsText(limit) == !ready)
        }
    }
}
