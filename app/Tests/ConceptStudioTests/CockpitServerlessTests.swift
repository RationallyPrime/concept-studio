import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct CockpitServerlessTests {
    private func prompt(
        _ stage: H3CockpitGraph.Stage, validating: Bool = false, reroll: Bool = false,
        preset: String = "Full 30-step"
    ) throws -> JSONObject {
        let graph = try H3CockpitGraph.bundled()
        return try graph.prompt(
            for: .init(scene: "", seconds: 2, shotCount: 1, seed: 42), stage: stage,
            branches: [.manualPrompts, .sparseAttention, .notifications],
            overrides: [
                .init(node: "49", input: "preset"): .string(preset),
                .init(node: "18", input: "aspect_ratio.megapixels"): .double(0.2),
                .init(node: "15", input: "validate_only"): .bool(validating),
                .init(node: "71", input: "action"): .string(reroll ? "reroll last" : "generate"),
                .init(node: "35", input: "shots_json"): .string(
                    #"[{"text":"A red wooden ball rolls across a blue table. A soft knock.","seconds":0,"#
                        + #""seed_offset":0}]"#
                ),
            ]
        )
    }

    @Test(arguments: [false, true], ["Full 30-step", "Turbo 4-step", "Turbo 8-step", "Pika Flex 6-step"])
    func cockpitQueueFixture(validating: Bool, preset: String) throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let request = try CockpitServerlessRequest(
            graph: prompt(.generateOnly, validating: validating, preset: preset), stage: .generateOnly, project: root
        )
        #expect(request.route == .cockpit(.fl2va))
        #expect(request.graph["87"] == nil && request.notify && request.chime)
        #expect(request.graph["127"] == nil && request.graph["71"] != nil)
        let client = RunPodServerless(key: "offline", transport: RefPackTestHub(), render: request.route)
        let body = try JSONValue.object(client.submission(request.payload())).pythonDumpsData()
        let file = root.appendingPathComponent("cockpit.json")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try body.write(to: file)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = ["python3", "-B", "-c", """
        import json, sys
        from pathlib import Path
        import cockpit_serverless as worker
        graph = Path('../../app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json')
        worker.validate(json.loads(Path(sys.argv[1]).read_bytes())['input'], json.loads(graph.read_bytes()))
        """, file.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        if let path = ProcessInfo.processInfo.environment["CONCEPT_STUDIO_COCKPIT_FIXTURES"], !path.isEmpty {
            let folder = URL(fileURLWithPath: path, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = validating ? "cockpit-validate.json" : "cockpit-generate.json"
            let prefix = preset == "Full 30-step" ? "" : String(preset.prefix(7)) + "-"
            try body.write(to: folder.appendingPathComponent(prefix + name), options: .atomic)
        }
    }

    @Test func cockpitRejectsUnknownImportedProviderFieldsOnTheMac() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var draft = try H3CockpitGraph.Draft(prompt(.generateOnly))
        draft.set("71", "custom_provider", .string("never send"))
        #expect(throws: StudioError.self) {
            try CockpitServerlessRequest(graph: draft.nodes, stage: .generateOnly, project: root)
        }
    }

    @Test func cockpitContinuationRequiresOriginalRun() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let raw = try prompt(.generateOnly)
        let first = try CockpitServerlessRequest(graph: raw, stage: .generateOnly, project: root)
        for stage in [H3CockpitGraph.Stage.enhanceOnly, .assembleOnly, .enhanceAndAssemble] {
            #expect(throws: StudioError.self) {
                try CockpitServerlessRequest(graph: prompt(stage), stage: stage, project: root)
            }
        }
        let saved = try CockpitServerlessRequest.stateURL(in: root, key: first.stateKey)
        try AtomicFile.write(Data("saved state fixture".utf8), to: saved)
        let next = try CockpitServerlessRequest(graph: raw, stage: .generateOnly, project: root)
        #expect(next.stateKey != first.stateKey && next.files.isEmpty)
        for stage in H3CockpitGraph.Stage.allCases where stage != .gptImageOnly {
            let graph = try prompt(stage, reroll: stage.generates)
            let request = try CockpitServerlessRequest(graph: graph, stage: stage, project: root)
            #expect(request.stateKey == first.stateKey && request.files.first?.name == "run")
            #expect(try request.payload()["run"]?.objectValue?["data"] != nil)
        }
    }
}

extension CockpitServerlessTests {
    private func results(corrupt: Bool = false, partial: Bool = false) -> [JSONValue] {
        let files = [("result-0.mp4", "first"), ("result-1.mov", "second"), ("state.h3run", "run")]
        let chunks = files.map { name, body -> JSONValue in
            let bytes = Data((corrupt && name == "state.h3run" ? "bad" : body).utf8)
            return .object([
                "path": .string(name),
                "chunk": .int(0),
                "chunks": .int(1),
                "data": .string(bytes.base64EncodedString()),
            ])
        }
        let manifest = files.map { name, body -> JSONValue in
            .object(["path": .string(name), "size": .int(body.utf8.count), "sha256": .string(sha256(Data(body.utf8)))])
        }
        return chunks + [.object(["files": .array(manifest), "cockpit": .object([
            "report": .string("Worker report"), "partial": .bool(partial), "number": .int(1),
        ])])]
    }

    @Test func cockpitOnlyQueuesLocalProjectsAndManualPrompts() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = H3CockpitRun(
            project: root,
            preferences: isolatedPreferences(),
            graphURL: root.appendingPathComponent("missing.json")
        )
        #expect(session.usesCockpitQueue)
        session.selectStage(.generateOnly)
        #expect(throws: StudioError.self) { try session.cockpitRequest() }
        let input = try session.cockpitWritingInput()
        try session.useCockpitPrompts(Array(repeating: "A red ball rolls.", count: input.beatFrames.count))
        let request = try session.cockpitRequest()
        #expect(request.route == .cockpit(.fl2va))
        #expect(request.graph["127"] == nil && request.graph["236"] == nil)
        #expect(request.files.isEmpty)
        let approval = StudioSession.CockpitReview(request: request, price: .init(
            hourlyRate: 3.69, seconds: StudioSession.CockpitReview.limit(session.renderBudget, rate: 3.69),
            account: "one"
        ), destination: nil)
        try approval.verify(session, owner: nil, account: "one", rate: 3.69)
        #expect(throws: StudioError.self) { try approval.verify(session, owner: nil, account: "two", rate: 3.69) }
        #expect(throws: StudioError.self) { try approval.verify(session, owner: nil, account: "one", rate: 3.70) }
        session.server = "http://localhost:8188"
        #expect(!session.usesCockpitQueue)
        #expect(throws: StudioError.self) { try approval.verify(session, owner: nil, account: "one", rate: 3.69) }
        session.selectServerless()
        #expect(session.usesCockpitQueue)
        let file = root.appendingPathComponent("picture.png")
        let bytes = Data("picture".utf8)
        try bytes.write(to: file)
        try session.retainCockpitInput(file, field: #require(session.field("88.image")))
        try session.setValue(.bool(true), for: #require(session.field("startFrame")))
        let attached = try session.cockpitRequest()
        #expect(attached.files.map(\.name) == [sha256(bytes) + ".png"])
        #expect(throws: StudioError.self) { try approval.verify(session, owner: nil, account: "one", rate: 3.69) }
        try Data("changed".utf8).write(to: #require(attached.files.first).source.url)
        #expect(throws: StudioError.self) { try attached.payload() }
        #expect(throws: StudioError.self) { try session.cockpitRequest() }
    }

    @Test func cockpitInterruptedDownloadCannotReplaceAnUnrelatedRun() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let key = String(repeating: "a", count: 64)
        let saved = try CockpitServerlessRequest.stateURL(in: root, key: key)
        let prior = Data("previous".utf8)
        try AtomicFile.write(prior, to: saved)
        let id = UUID()
        let movie = root.appendingPathComponent("renders/cockpit/\(id.uuidString).mp4")
        var pages = try ServerlessMovie(output: root.appendingPathComponent("download"))
        try pages.save(results(corrupt: true))
        #expect(throws: StudioError.self) {
            try pages.saveCockpitFiles(
                in: root,
                id: id,
                key: key,
                number: 1,
                validating: false,
                assembles: true,
                prior: sha256(prior)
            )
        }
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        #expect(try Data(contentsOf: saved) == prior)
        var clean = try ServerlessMovie(output: root.appendingPathComponent("complete"))
        try clean.save(results())
        try await clean.recoverCockpitManifest()
        #expect(clean.drained)
        #expect(throws: StudioError.self) {
            try clean.saveCockpitFiles(
                in: root,
                id: id,
                key: key,
                number: 1,
                validating: false,
                assembles: true,
                prior: nil
            )
        }
        #expect(!FileManager.default.fileExists(atPath: movie.path))
        for _ in 0 ..< 2 {
            let result = try clean.saveCockpitFiles(
                in: root,
                id: id,
                key: key,
                number: 1,
                validating: false,
                assembles: true,
                prior: sha256(prior)
            )
            #expect(result.extensions == ["mp4", "mov"])
            #expect(try Data(contentsOf: movie) == Data("first".utf8))
            #expect(try Data(contentsOf: saved) == Data("run".utf8))
        }
    }

    @Test(arguments: [false, true]) func cockpitRecoveryReadsOnceWithoutResubmitting(stop: Bool) async throws {
        let root = temporaryTestDirectory()
        let prefs = IsolatedDefaults()
        defer { prefs.remove(); try? FileManager.default.removeItem(at: root) }
        let wire = ServerlessLifecycleWire(
            streams: [.items(state: "COMPLETED", items: results(partial: true))],
            status: (stop ? "CANCELLED" : "COMPLETED", nil, 18000)
        )
        let session = makeTestSession(preferences: prefs.defaults, computeURL: root.appendingPathComponent("jobs.json"))
        session.gpu.provider = RunPodProvider(key: "rpa_cockpit_fixture", transport: wire)
        let run = H3CockpitRun(
            project: root,
            preferences: prefs.defaults,
            graphURL: root.appendingPathComponent("none")
        )
        session.cockpit = run
        let take = try CockpitServerlessRequest(graph: prompt(.generateOnly), stage: .generateOnly, project: root)
        let endpoint = RunPodServerless.Endpoint(endpointID: "cockpit", templateID: "tpl", image: "test-image")
        try prefs.defaults.set(JSONEncoder().encode(endpoint), forKey: session.gpu.renderEndpointKey(take.route))
        var row = ComputeJob(kind: .render, origin: root, state: .unknown)
        row.externalEndpoint = endpoint.queueURL
        row.request = .render(graph: JSONValue.object(take.graph).pythonDumpsData(), stage: take.stage, external: nil)
        session.compute.jobs.restore([row])
        var receipt = CockpitReceipt.attempt(
            row.id,
            at: endpoint.queueURL,
            stage: take.stage,
            prompt: take.graph,
            lease: nil
        )
        receipt.promptID = "accepted"
        receipt.queue = endpoint
        receipt.stateKey = take.stateKey
        receipt.executionRate = 3.0
        try run.save(receipt)
        #expect(row.isServerlessRender && row.awaitsAutomaticCollection)
        try await session.recoverCockpit(row, in: root, stop: stop)
        let done = try #require(session.compute.jobs.records.first)
        #expect(done.state == .failed && done.remoteID == "accepted")
        #expect(done.cost == 0.015)
        #expect(!run.hasPending)
        #expect(run.outputs.count == (stop ? 0 : 2))
        #expect(await wire.runRequests == 0)
        #expect(await wire.cancelRequests == (stop ? 1 : 0))
        #expect(await wire.streamRequests == (stop ? 0 : 2))
    }
}

extension CockpitServerlessTests {
    @Test func cockpitBindsTheLocalPackBeforeSubmittingAndKeepsExplicitSections() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let inputs = root.appendingPathComponent(".conceptstudio/cockpit/inputs")
        try FileManager.default.createDirectory(at: inputs, withIntermediateDirectories: true)
        let temp = inputs.appendingPathComponent("fixture")
        let env = ProcessInfo.processInfo.environment
        if let path = env["CONCEPT_STUDIO_COCKPIT_PACK"] {
            try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: temp)
        } else {
            let bundle = """
            {"format":"bexplains.references","version":1,"references":{"target":"h3","groups":[
            {"role":"character","entries":[{"kind":"image"},{"kind":"image"}]}]}}
            """
            try SafetensorsFile(
                metadata: [ReferenceAssetSafetensors.referencesMetaKey: bundle],
                tensors: ["one": .init(dtype: "U8", shape: [1], data: Data([1]))]
            ).write(to: temp)
        }
        let name = try RunArtifacts.sha256(of: temp) + ".references.safetensors"
        try FileManager.default.moveItem(at: temp, to: inputs.appendingPathComponent(name))
        var graph = try H3CockpitGraph.Draft(prompt(.generateOnly, preset: "Pika Flex 6-step"))
        graph.set("41", "unet_name", .string(ShotPlan.referenceCheckpoint))
        graph.set("192", "item_1", .string("refpack: conceptstudio/" + name))
        let request = try CockpitServerlessRequest(graph: graph.nodes, stage: .generateOnly, project: root)
        let fields = H3CockpitGraph.Draft(request.graph)
        let text = try #require(fields.input("35", "reference_sections")?.stringValue)
        #expect(text.contains("<Picture 2>"))
        #expect(text.contains("retention_analysis:"))
        #expect(request.route == .cockpit(.ref2va))
        if let folder = env["CONCEPT_STUDIO_COCKPIT_FIXTURES"], env["CONCEPT_STUDIO_COCKPIT_PACK"] != nil {
            try JSONValue.object(request.graph).pythonDumpsData().write(
                to: URL(fileURLWithPath: folder).appendingPathComponent("cockpit-pack-graph.json"), options: .atomic
            )
        }
        graph.set("192", "item_2", .string("refpack: conceptstudio/" + name))
        let repeated = try CockpitServerlessRequest(graph: graph.nodes, stage: .generateOnly, project: root)
        #expect(H3CockpitGraph.Draft(repeated.graph).input("35", "reference_sections") == .string(text))
        if env["CONCEPT_STUDIO_COCKPIT_PACK"] == nil {
            let mixed = try withPicture(graph, in: root, label: "Picture 3: the door | keep it red")
            #expect(mixed.contains("<Picture 3>"))
            #expect(!mixed.contains("<Picture 4>"))
            #expect(mixed.contains("the door") && mixed.contains("keep it red"))
        }
        graph.set("35", "reference_sections", .string("The director’s notes"))
        let edited = try CockpitServerlessRequest(graph: graph.nodes, stage: .generateOnly, project: root)
        #expect(H3CockpitGraph.Draft(edited.graph).input("35", "reference_sections") == .string("The director’s notes"))
    }

    @Test func plainPictureSectionsUseTheDirectorsLabelWithoutAWriter() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var graph = try H3CockpitGraph.Draft(prompt(.generateOnly))
        graph.set("41", "unet_name", .string(ShotPlan.referenceCheckpoint))
        let text = try withPicture(graph, in: root, label: "<Picture 1>: the kitchen wall")
        #expect(text.contains("<Picture 1>") && text.contains("the kitchen wall"))
    }

    private func withPicture(_ source: H3CockpitGraph.Draft, in root: URL, label: String) throws -> String {
        let folder = root.appendingPathComponent(".conceptstudio/cockpit/inputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("fixture")
        try Data([42]).write(to: file)
        let name = try RunArtifacts.sha256(of: file) + ".png"
        try FileManager.default.moveItem(at: file, to: folder.appendingPathComponent(name))
        var draft = source
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(
            for: .init(scene: "", seconds: 2, shotCount: 1, seed: 42), stage: .generateOnly,
            branches: [.reference1, .manualPrompts],
            overrides: [
                .init(node: "92", input: "image"): .string(name),
                .init(node: "41", input: "unet_name"): .string(ShotPlan.referenceCheckpoint),
                .init(node: "35", input: "shots_json"): source.input("35", "shots_json") ?? .string(""),
            ]
        )
        draft.nodes["92"] = nodes["92"]
        draft.set("92", "image", .string(name))
        draft.set("192", "picture_1", .array([.string("92"), .int(0)]))
        draft.set("192", "labels", .string(label))
        let request = try CockpitServerlessRequest(graph: draft.nodes, stage: .generateOnly, project: root)
        return try #require(H3CockpitGraph.Draft(request.graph).input("35", "reference_sections")?.stringValue)
    }
}
