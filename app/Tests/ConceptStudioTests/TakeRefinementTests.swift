import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct TakeRefinementTests {
    private struct Fixture {
        let project: ProductionProject
        let sceneID: String
        let generation: JSONObject
        var parent: TakeRecord

        func freeze() throws -> TakeRecord {
            try project.freezeRefinement(sceneID: sceneID, shotID: parent.shotID, takeID: parent.id)
        }

        @MainActor func choose() async throws {
            let choice = try await project.prepareChoice(sceneID: sceneID, shotID: parent.shotID, takeID: parent.id)
            try project.commitChoice(choice)
        }
    }

    private func fixture(
        _ root: URL,
        withCast: Bool,
        retainLatent: Bool = false,
        pika: Bool = false
    ) async throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Ferry")
        let shot = scene.shots[0]
        let id = UUID()
        let branches: Set<H3CockpitGraph.Branch> = withCast
            ? [
                .manualPrompts,
                .startFrame,
                .endFrame,
                .sageAttention,
                .int8Backend,
                .flexAttention,
                .generationPreview,
                .enhancementPreview,
            ]
            : [.manualPrompts, .sparseAttention]
        var settings: H3CockpitGraph.Overrides = [
            .init(node: "15", input: "run_name"): .string(id.uuidString),
            .init(node: "15", input: "crf"): .int(29),
            .init(node: "35", input: "shots_json"): .string(#"[{"text":"The ferry arrives.","seconds":5}]"#),
            .init(node: "49", input: "preset.refine_steps"): .int(11),
        ]
        if pika {
            settings[.init(node: "49", input: "preset")] = .string("Pika Flex 6-step")
            settings.removeValue(forKey: .init(node: "49", input: "preset.refine_steps"))
        }
        if withCast {
            settings[.init(node: "41", input: "unet_name")] = .string(ShotPlan.referenceCheckpoint)
            settings[.init(node: "35", input: "reference_sections")] = .string("A ferry in <Picture 1>.")
            settings[.init(node: "88", input: "image")] = .string("first.png")
            settings[.init(node: "90", input: "image")] = .string("last.png")
        }
        let graph = try H3CockpitGraph.bundled().prompt(
            for: .init(scene: "The ferry arrives.", seconds: 5, shotCount: 1, seed: 924),
            stage: .generateOnly, branches: branches, overrides: settings
        )
        var take = TakeRecord(
            takeID: id, shotID: shot.id, sceneRevision: scene.revision,
            request: .init(
                recipeID: .clip,
                seed: 924,
                expectedFrameCount: 124,
                graph: graph,
                branches: branches,
                guideFrames: [0, 123],
                beats: [.init(text: "The ferry arrives.", frameCount: 124)],
                reviewedPrompt: "The ferry arrives.",
                requestedSeconds: 5
            ),
            inputs: []
        )
        let files = withCast ? try addCast(to: &take, root: root) : [:]
        take.execution.retainLatent = retainLatent
        let generation = try take.prepareHubTake(files: files, directory: root)
        // Refinement must still work after the original guide files are gone.
        for guide in take.inputs where guide.role == "startFrame" || guide.role == "endFrame" {
            try FileManager.default.removeItem(at: root.appendingPathComponent(guide.retainedPath))
        }
        take.execution.modelRevisions = try [H3VideoVariant.repo: take.serverlessVariant.revision]
        take.execution.state = .done
        let folder = try project.takeFolder(sceneID: scene.id, shotID: shot.id, id: id)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("take.mp4")
        let latent = folder.appendingPathComponent("source.h3latent")
        try ProductionMovieFixture.copy(frames: 124, to: movie)
        try Data([1, 2, 3]).write(to: latent)
        func output(_ file: URL, _ role: TakeOutput.Role, media: TakeMedia? = nil) throws -> TakeOutput {
            try TakeOutput(
                server: .init(filename: file.lastPathComponent, subfolder: "", type: "output"), role: role,
                relativePath: ComputeJobRequest.relative(file, within: root), format: file.pathExtension,
                byteCount: Data(contentsOf: file).count, digest: RunArtifacts.sha256(of: file),
                downloadedAt: Date(), media: media
            )
        }
        take.outputs = try await [output(movie, .playable, media: TakeMedia.measure(movie)), output(latent, .latent)]
        try project.saveTake(take, sceneID: scene.id)
        return Fixture(project: project, sceneID: scene.id, generation: generation, parent: take)
    }

    private func addCast(to take: inout TakeRecord, root: URL) throws -> [String: RenderHubFile] {
        let adapter = String(repeating: "a", count: 64)
        let pack = String(repeating: "b", count: 64)
        let bundle = String(repeating: "c", count: 64)
        take.inputs = [
            .init(
                role: "adapter",
                slot: "Ferry",
                strength: 0.7,
                socket: CockpitLoRAValues.rows,
                digest: adapter,
                retainedPath: "unused"
            ),
            .init(
                role: "refpack",
                slot: "Pier",
                socket: .init(node: "192", input: "item_1"),
                digest: bundle,
                retainedPath: "unused",
                bundleLayout: .init(header: Data([9]), parts: ["one": .init(digest: pack, key: "shore")])
            ),
        ]
        for (role, node) in [("startFrame", "88"), ("endFrame", "90")] {
            let file = root.appendingPathComponent(role + ".png")
            try Data(role.utf8).write(to: file)
            try take.inputs.append(.init(
                role: role, slot: role, socket: .init(node: node, input: "image"),
                digest: RunArtifacts.sha256(of: file), retainedPath: file.lastPathComponent
            ))
        }
        return Dictionary(uniqueKeysWithValues: [adapter, pack].map {
            ($0, RenderHubFile(url: "https://example.invalid/" + $0, sha256: $0, bytes: 42))
        })
    }

    @Test(arguments: [false, true])
    func freezesOnlyRefinementWithExactParentSettingsAndNoLiveGuides(withCast: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, withCast: withCast)
        #expect(throws: StudioError.self) { try f.freeze() }
        try await f.choose()
        try f.project.addToScene(shotID: f.parent.shotID, sceneID: f.sceneID)
        let edit = try f.project.edit(for: f.sceneID)
        let child = try f.freeze()
        #expect(child.isRefinement && child.id != f.parent.id && child.parentTakeID == f.parent.id)
        #expect(child.request.stage == .enhanceOnly && child.outputs.isEmpty && child.execution.state == .waiting)
        #expect(child.refinementSourceDigest == f.parent.completedMovie?.digest)
        #expect(child.request.seed == f.parent.request.seed && child.request.beats == f.parent.request.beats)
        #expect(child.request.expectedFrameCount == 124 && child.request.requestedSeconds == 5)
        #expect(child.request.reviewedPrompt == f.parent.request.reviewedPrompt)
        #expect(child.execution.hubFiles == f.parent.execution.hubFiles)
        #expect(child.execution.modelRevisions == f.parent.execution.modelRevisions)
        let retained = f.parent.inputs.filter { $0.role == "adapter" || $0.role == "refpack" }
        #expect(child.inputs.dropLast() == retained[...])
        let latent = try #require(child.inputs.last)
        #expect(latent.socket == .init(node: "15", input: "run_name") && latent.role == "latent")
        #expect(latent.digest == f.parent.outputs[1].digest && latent.retainedPath == f.parent.outputs[1].relativePath)
        let nodes = child.request.graph
        let graph = H3CockpitGraph.Draft(nodes)
        let core = Set(["15", "18", "27", "41", "49", "50", "81", "140", "155", "192", "300"])
        #expect(Set(nodes.keys) == (withCast ? core.union(["52", "206", "215:205"]) : core))
        #expect(graph.input("192", "start_frame") == nil && graph.input("192", "end_frame") == nil)
        #expect(graph.input("15", "run_number") == .int(0))
        #expect(graph.input("15", "run_name") == .string(latent.digest + ".h3latent"))
        #expect(graph.input("15", "next_free") == .bool(false))
        #expect(graph.input("15", "draft") == .bool(false))
        #expect(graph.input("81", "run") == .array([.string("15"), .int(0)]))
        #expect(graph.input("81", "options") == .array([.string("140"), .int(0)]))
        #expect(graph.input("81", "if_exists") == .string("error"))
        #expect(graph.input("81", "selection") == .string("all"))
        #expect(graph.input("140", "latent_upscale") == .string("H3 latent 3D"))
        #expect(graph.input("140", "latent_upscale.scale") == .double(1.5))
        #expect(graph.input("140", "refine") == .bool(true))
        for input in ["hdr", "interpolation", "pixel_upscale"] {
            #expect(graph.input("140", input) == .string("off"))
            #expect(!child.request.controls.keys.contains { $0.hasPrefix("140." + input + ".") })
        }
        let original = H3CockpitGraph.Draft(f.parent.request.graph)
        #expect(graph.input("15", "crf") == .int(29))
        #expect(graph.input("15", "seed") == original.input("15", "seed"))
        #expect(graph.input("15", "seed_from_run") == original.input("15", "seed_from_run"))
        #expect(graph.input("155", "loras") == original.input("155", "loras"))
        #expect(graph.input("192", "item_1") == original.input("192", "item_1"))
        #expect(graph.input("49", "preset.refine_steps") == .int(11))
        #expect(try child.serverlessVariant == f.parent.serverlessVariant)
        #expect(try f.project.edit(for: f.sceneID) == edit)
        #expect(try f.project.takeIDs(sceneID: f.sceneID, shotID: f.parent.shotID) == [f.parent.id])
    }

    @Test(arguments: [false, true])
    func stagingReusesOriginalPinsAndOnlyTransfersTheLatent(withCast: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, withCast: withCast, retainLatent: true)
        try await f.choose()
        var child = try f.freeze()
        let plan = try await ServerlessPost(take: child, project: f.project) {
            Issue.record("An inline latent should not look up a publishing account.")
            return nil
        }
        let pins = f.parent.execution.hubFiles ?? [:]
        #expect(plan.media.map(\.input.role) == ["latent"])
        #expect(plan.destination == nil && plan.retainedPins == pins)
        #expect(child.serverlessFileExtension == "mp4")
        #expect(child.displayRecipe == "H3 latent refinement")
        let price = ServerlessPost.Price(hourlyRate: 2.7, seconds: H3VideoVariant.timeout, account: "user")
        let approval = ServerlessPost.Approval(plan: plan, price: price)
        func verify(_ record: TakeRecord) throws {
            try approval.verify(
                record, owner: nil, account: "user", rate: 2.7, project: f.project, sceneID: f.sceneID
            )
        }
        try verify(child)
        var wrong = child
        wrong.parentTakeID = UUID()
        #expect(throws: (any Error).self) { try verify(wrong) }
        if withCast {
            #expect(throws: StudioError.self) { try wrong.prepareHubPost(plan, pins: [:]) }
        }
        let original = child.request.graph
        let payload = try child.prepareHubPost(plan, pins: pins)
        try checkWorkerRequests(generation: f.generation, refinement: payload)
        #expect(payload["parent_sha256"] == .string(f.parent.outputs[0].digest))
        #expect(payload["retain_latent"] == nil)
        let assets = try #require(payload["assets"]?.objectValue)
        #expect(assets.keys.count == (withCast ? 3 : 1))
        let name = f.parent.outputs[1].digest + ".h3latent"
        #expect(assets[name]?.objectValue?["data"] == .string("AQID"))
        #expect(child.request.graph == original)
        #expect(child.request.graph["71"] == nil && child.request.graph["88"] == nil)
        #expect(try child.serverlessVariant == f.parent.serverlessVariant)
        #expect(child.execution.hubFiles == pins)
        let media = try #require(f.parent.completedMovie?.media)
        func result(_ scale: Int, _ tracks: Int) -> TakeMedia {
            .init(
                startSeconds: 0, frameCount: media.frameCount, frameRateNumerator: media.frameRateNumerator,
                frameRateDenominator: media.frameRateDenominator, durationSeconds: media.durationSeconds,
                presentationTimes: media.presentationTimes, width: media.width * scale, height: media.height * scale,
                audioTracks: tracks
            )
        }
        #expect(child.accepts(result(2, 1)))
        #expect(!child.accepts(result(1, 1)))
        #expect(!child.accepts(result(2, 0)))
    }

    private func checkWorkerRequests(generation: JSONObject, refinement: JSONObject) throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let paths = ProcessInfo.processInfo.environment["PATH"]?.split(separator: ":") ?? []
        let candidates = paths.map { URL(fileURLWithPath: String($0)).appendingPathComponent("python3") }
        let python = Process()
        python.executableURL = try #require(candidates.first { FileManager.default.isExecutableFile(atPath: $0.path) })
        python.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        python.arguments = [
            "-B", "-c", """
            import json, sys
            from pathlib import Path
            from render_serverless import check_graph, inputs_for, latent_source, refinement_source
            template = json.loads(Path(sys.argv[1]).read_bytes())
            generation, refinement = map(json.loads, sys.argv[2:])
            assert generation["retain_latent"]
            for job in (generation, refinement):
                check_graph(job["graph"], template)
                assert inputs_for(job["graph"]).keys() == job["assets"].keys()
            movie = refinement["parent_sha256"]
            source = latent_source(generation["graph"], movie)
            expected = refinement_source(source, refinement.get("refine_without_speed", False))
            assert expected == latent_source(refinement["graph"], movie)
            """,
            repo.appendingPathComponent("app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json").path,
            JSONValue.object(generation).pythonDumps(), JSONValue.object(refinement).pythonDumps(),
        ]
        try python.run()
        python.waitUntilExit()
        #expect(python.terminationStatus == 0)
    }

    @Test func cleanPassStartsFromTheSamePikaLatentAndPreservesTheCast() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, withCast: true, retainLatent: true, pika: true)
        try await f.choose()
        let original = try f.freeze()
        #expect(original.hasSpeedAdapter)
        let clean = try f.project.freezeRefinement(
            sceneID: f.sceneID, shotID: f.parent.shotID, takeID: f.parent.id, withoutSpeed: true
        )
        #expect(clean.request.stage == .enhanceOnly && !clean.hasSpeedAdapter)
        #expect(clean.inputs == original.inputs && clean.refinementSourceDigest == original.refinementSourceDigest)
        #expect(clean.request.graph["71"] == nil)
        for node in original.request.graph.keys where node != "49" {
            #expect(clean.request.graph[node] == original.request.graph[node])
        }
        let graph = H3CockpitGraph.Draft(clean.request.graph)
        #expect(graph.input("49", "preset.lora") == .string("None"))
        #expect(graph.input("49", "preset.refine_steps") == .int(8))
        #expect(graph.input("49", "preset.refine_sampler") == .string("euler"))
        #expect(graph.input("49", "preset.refine_scheduler") == .string("simple"))
        #expect(graph.input("49", "preset.refine_denoise")?.doubleValue == 0.25)
        let repeated = try f.project.freezeRefinement(
            sceneID: f.sceneID, shotID: f.parent.shotID, takeID: f.parent.id, withoutSpeed: true
        )
        #expect(repeated.request.graph == clean.request.graph)
        #expect(try f.freeze().request.graph == original.request.graph)
        let restored = try JSONDecoder().decode(TakeRecord.self, from: JSONEncoder().encode(clean))
        #expect(restored.refineWithoutSpeed == true)
        let plan = try await ServerlessPost(take: restored, project: f.project) { nil }
        var sibling = restored
        let payload = try sibling.prepareHubPost(plan, pins: plan.retainedPins)
        #expect(payload["refine_without_speed"] == .bool(true))
        try checkWorkerRequests(generation: f.generation, refinement: payload)
    }

    @Test func matchedSpeedRefinementUsesTheSameArchiveAndKeepsTheBase() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, withCast: false, retainLatent: true, pika: true)
        try await f.choose()
        let parent = f.generation
        #expect(parent["retain_latent"] == .bool(true))
        let directory = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_REFINEMENT_OUTPUT"]
            .map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let directory {
            try JSONValue.object(parent).pythonDumpsData().write(to: directory.appendingPathComponent("pika.json"))
        }
        for clean in [false, true] {
            var record = try f.project.freezeRefinement(
                sceneID: f.sceneID, shotID: f.parent.shotID, takeID: f.parent.id, withoutSpeed: clean
            )
            let plan = try await ServerlessPost(take: record, project: f.project) { nil }
            let child = try record.prepareHubPost(plan, pins: plan.retainedPins)
            #expect(child["refine_without_speed"] == (clean ? .bool(true) : nil))
            #expect(record.hasSpeedAdapter != clean)
            try checkWorkerRequests(generation: parent, refinement: child)
            if let directory {
                let name = clean ? "clean.json" : "kept.json"
                try JSONValue.object(child).pythonDumpsData().write(to: directory.appendingPathComponent(name))
            }
        }
    }

    @Test func retentionIsExplicitAndDoesNotChangeTheGenerationGraph() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var take = try await fixture(root, withCast: false).parent
        let initial = try take.prepareHubTake(files: [:], directory: root)
        #expect(initial["retain_latent"] == nil)
        take.execution.retainLatent = true
        let saving = try take.prepareHubTake(files: [:], directory: root)
        #expect(saving["retain_latent"] == .bool(true))
        #expect(saving["graph"] == initial["graph"])
    }

    @Test func rejectsAChangedMovieLatentOrModelAndAnUnfinishedTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root, withCast: true)
        try await f.choose()
        func rejected(_ change: (inout TakeRecord) -> Void) throws {
            var invalid = f.parent
            change(&invalid)
            try f.project.saveTake(invalid, sceneID: f.sceneID)
            #expect(throws: StudioError.self) { try f.freeze() }
        }
        try rejected { take in
            var draft = H3CockpitGraph.Draft(take.request.graph)
            draft.set("49", "preset", .string("Custom"))
            draft.set(ShotPlan.refineDenoise, .double(0))
            take.request.graph = draft.nodes
        }
        try rejected { take in
            var draft = H3CockpitGraph.Draft(take.request.graph)
            draft.set(ShotPlan.refineDenoise, .double(1.1))
            take.request.graph = draft.nodes
        }
        try rejected { $0.outputs.removeLast() }
        try rejected { $0.execution.state = .collecting }
        try rejected { $0.request.renderModel = .ltx25 }
        try rejected { $0.execution.modelRevisions = [H3VideoVariant.repo: H3VideoVariant.fl2va.revision] }
        try rejected { $0.execution.hubFiles = [:] }
        try rejected { $0.request.stage = .enhanceOnly }
        try rejected { $0.execution = TakeExecution(state: .done, attemptID: UUID()) }
        try f.project.saveTake(f.parent, sceneID: f.sceneID)
        for output in f.parent.outputs {
            let file = root.appendingPathComponent(output.relativePath)
            let original = try Data(contentsOf: file)
            var altered = original
            altered[0] ^= 1
            try altered.write(to: file)
            #expect(throws: StudioError.self) { try f.freeze() }
            try original.write(to: file)
        }
    }
}

extension CockpitComfyClientTests {
    @Test func h3ImageEditChecksThePodCatalogForBatchAndSourceNodes() async throws {
        let graph = try H3ImageGraph.make(
            prompt: "Light the pier.", width: 768, height: 448, seeds: [1, 2, 3, 4],
            source: .edit("pier.png"), prefix: "pier"
        )
        let inventory = """
        {
          "CLIPLoader":{"input":{"required":{"clip_name":[["\(H3ImageGraph.encoder)"]]}}},
          "VAELoader":{"input":{"required":{"vae_name":[["\(H3ImageGraph.decoder)"]]}}},
          "UNETLoader":{"input":{"required":{"unet_name":[["\(H3ImageGraph.checkpoint)"]]}}},
          "MiniMaxH3ImageConditioning":{"input":{}}, "LoadImage":{"input":{}}, "BatchImagesNode":{"input":{}},
          "ConditioningZeroOut":{"input":{}}, "KSampler":{"input":{}},
          "VAEDecode":{"input":{}}, "SaveImage":{"input":{}}
        }
        """
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(inventory), .init("[]"),
            .init(inventory.replacingOccurrences(of: "BatchImagesNode", with: "Other")), .init("[]"),
            .init(inventory.replacingOccurrences(of: "LoadImage", with: "Other")), .init("[]"),
        ])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: "https://gpu.invalid")), session: session)
        try await H3ImageGraph.check(graph, on: client)
        for missing in ["BatchImagesNode", "LoadImage"] {
            await #expect { try await H3ImageGraph.check(graph, on: client) } throws: { error in
                error.localizedDescription.contains(missing)
            }
        }
    }
}
