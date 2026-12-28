import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

extension CockpitComfyClientTests {
    @MainActor @Test func editsSurviveStationAndProjectChangesAndQueueTheSelectedTopology() async throws {
        let directory = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let noImport = directory.appending(path: "absent.json")
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"generate-job"}"#),
            .init(#"{"generate-job":{"status":{"completed":true},"outputs":{"71":{"text":["Kept saved take."]}}}}"#),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(project: directory, preferences: prefs, session: session, graphURL: noImport)
        #expect(run.catalog?.stations.first?.title == "Cockpit Deck")
        #expect(run.inputs != nil)
        let seed = try #require(run.field("15.seed"))
        let scene = try #require(run.field("127.scene"))
        run.setValue(.int(180), for: seed)
        run.setValue(.string("A lighthouse at dusk."), for: scene)
        try run.setValue(.string("increment"), for: #require(run.field("seedBehavior")))
        run.selectStage(.generateOnly)
        try run.setValue(.bool(true), for: #require(run.field("flexAttention")))
        #expect(run.value(forID: "sparseAttention") == .bool(false))
        run.selectedStationID = "engine"
        #expect(run.value(for: scene) == .string("A lighthouse at dusk."))

        let reopened = H3CockpitRun(project: directory, preferences: prefs, session: session, graphURL: noImport)
        #expect(reopened.value(for: seed) == .int(180))
        reopened.server = "https://render.invalid"
        reopened.render()
        await reopened.task?.value
        #expect(reopened.problem == "" && !reopened.hasPending)
        #expect(reopened.lastReport == "Kept saved take.")
        #expect(reopened.value(for: seed) == .int(181))
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        let body = try JSONValue(parsing: #require(requests.first?.httpBody)).objectValue
        let graph = try #require(body?["prompt"]?.objectValue)
        #expect(graph["71"] != nil && graph["81"] == nil && graph["86"] == nil)
        #expect(graph["15"]?.objectValue?["inputs"]?.objectValue?["seed"] == .int(180))
        #expect(graph["52"] != nil)
        #expect(graph["300"]?.objectValue?["inputs"]?.objectValue?["sparse_attention"] == .string("off"))
        #expect(body?["client_id"]?.stringValue != nil)
    }

    @MainActor @Test func offlineMemoryProfileUpdatesControlsAndQueuedGraph() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"job"}"#),
            .init(#"{"job":{"status":{"completed":true},"outputs":{"71":{"text":["Done."]}}}}"#),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: folder,
            preferences: prefs,
            session: session,
            graphURL: folder.appending(path: "absent")
        )
        #expect(run.value(forID: "50.profile.feedforward_chunks") == .int(4))
        #expect(run.value(forID: "50.profile.tiled_vae") == .bool(false))
        try run.setValue(.string("32 GB · RTX 5090"), for: #require(run.field("50.profile")))
        let expected: [String: JSONValue] = [
            "profile.feedforward_chunks": .int(2), "profile.attention_head_chunks": .int(4),
            "profile.tile_size": .int(512), "profile.tiled_vae": .bool(true),
            "profile.offload_text_encoder": .bool(true),
        ]
        for (input, value) in expected {
            #expect(run.value(forID: "50." + input) == value)
        }
        run.selectStage(.generateOnly)
        run.server = "https://render.invalid"
        run.render()
        await run.task?.value
        #expect(run.problem.isEmpty && run.lastReport == "Done.")
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        let body = try JSONValue(parsing: #require(requests.first?.httpBody)).objectValue
        let inputs = try #require(body?["prompt"]?.objectValue?["50"]?.objectValue?["inputs"]?.objectValue)
        for (input, value) in expected {
            #expect(inputs[input] == value)
        }
    }

    @MainActor @Test func podChoicesAndWriterSummaryFollowTheSelectedInputs() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let info = """
        {"MMH3Models":{"input":{"required":{"unet_name":[["pod-only.safetensors"]]}}},
         "LoadImage":{"input":{"required":{"image":[["original.png"]]}}}}
        """
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(info), .init(#"["one.safetensors"]"#),
            .init(#"{"name":"uploaded.png","subfolder":"","type":"input"}"#),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: folder,
            preferences: prefs,
            session: session,
            graphURL: folder.appending(path: "absent")
        )
        let diffusion = try #require(run.field("41.unet_name"))
        let cached = try run.choices(for: diffusion).map { try H3VideoVariant(checkpoint: $0) }
        #expect(cached == [.fl2va, .ref2va])
        run.server = "https://render.invalid"
        await run.connect()
        #expect(run.choices(for: diffusion) == ["pod-only.safetensors"])
        #expect(run.availableLoRAs == ["one.safetensors"])
        run.setValue(.string("pod-only.safetensors"), for: diffusion)
        #expect(run.value(for: diffusion) == .string("pod-only.safetensors"))
        let policy = try #require(run.field("71.if_exists"))
        #expect(policy.optionTitle("skip") == "Keep")
        run.setValue(.string("skip"), for: policy)
        #expect(run.value(for: policy) == .string("skip"))
        try run.setValue(.string("studio/writer"), for: #require(run.field("127.openrouter_model")))
        try run.setValue(.bool(false), for: #require(run.field("127.explicit")))
        #expect(run.writerSummary == "OpenRouter writer · studio/writer · Explicit mode off")
        try run.setValue(.string("local (Lilith on vLLM)"), for: #require(run.field("127.backend")))
        try run.setValue(.string("studio/local-writer"), for: #require(run.field("127.download_repo")))
        try run.setValue(.bool(true), for: #require(run.field("127.explicit")))
        #expect(run.writerSummary == "Local writer · studio/local-writer · Explicit mode on")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let local = folder.appending(path: "local.png")
        try Data([137, 80, 78, 71]).write(to: local)
        let firstFrame = try #require(run.field("88.image"))
        await run.upload(local, for: firstFrame)
        #expect(run.value(for: firstFrame) == .string("uploaded.png"))
        let anotherFrame = try #require(run.field("90.image"))
        #expect(run.choices(for: anotherFrame) == ["original.png", "uploaded.png"])
        run.server = "https://elsewhere.invalid"
        #expect(run.choices(for: diffusion).isEmpty && run.availableLoRAs.isEmpty)
    }

    @MainActor @Test func offlineDemoOpensAllStationsWithoutRequests() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(project: folder, preferences: prefs, session: session, demo: true)
        #expect(run.catalog?.stations.count == 10 && run.inputs != nil)
        run.server = "https://render.invalid"
        await run.connect()
        run.render()
        #expect(!run.working && !run.hasPending)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests }.isEmpty)
    }

    @Test func assemblesAndReturnsIndependentPlateFromItsDurableOutput() async throws {
        let history = """
        {"job":{"status":{"completed":true},"outputs":{
            "86":{"images":[{"filename":"take.mov","subfolder":"S","type":"output"}]},
            "111":{"images":[{"filename":"plate.png","subfolder":"P","type":"output"}]},
            "112":{"images":[{"filename":"temp.png","subfolder":"","type":"temp"}]}
        }}}
        """
        let session = CockpitComfyTestProtocol.session(replies: [.init(history)])
        defer { session.invalidateAndCancel() }
        let client = try CockpitComfyClient(baseURL: #require(URL(string: "https://render.invalid")), session: session)
        guard case let .stageOutput(files, _, _) = try await client.history(promptID: "job", keepStageOutputs: true)
        else { Issue.record("Missing stage output"); return }
        #expect(files.map(\.filename) == ["take.mov", "plate.png"])
    }

    @MainActor @Test func presetChangesResetChildEditsAndLoRATextEditsUpdateTheRows() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let run = H3CockpitRun(project: folder, preferences: prefs, graphURL: folder.appending(path: "absent"))
        let steps = try #require(run.field("49.preset.steps"))
        let preset = try #require(run.field("49.preset"))
        run.setValue(.int(24), for: steps)
        run.setValue(.string("Turbo 4-step"), for: preset)
        #expect(run.value(for: steps) == .int(4))
        let rows = try #require(run.field("155.loras"))
        let text = try #require(run.field("155.text"))
        run.setValue(
            .array([.object(["name": .string("old"), "strength": .double(0.8), "active": .bool(true)])]),
            for: rows
        )
        #expect(run.value(for: text)?.stringValue?.contains("old") == true)
        run.setValue(.string("<lora:new:0.5"), for: text)
        #expect(!run.problem.isEmpty)
        run.setValue(.string("<lora:new:0.5>"), for: text)
        let entries = try #require(run.value(for: rows)?.objectValue?["__value__"]?.arrayValue)
        #expect(entries
            .contains { $0.objectValue?["name"] == .string("new") && $0.objectValue?["active"] == .bool(true) })
    }

    @MainActor @Test func rejectedGraphUnlocksControlsAndAcceptedPlateSurvivesMissingMovie() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let rejection = #"{"error":{"message":"Unknown diffusion model"}}"#
        let accepted = #"{"prompt_id":"job","node_errors":{"71":{"errors":[{"message":"Invalid model selection"}]}}}"#
        let descriptor = #"{"filename":"plate.png","subfolder":"","type":"output"}"#
        let history = """
        {"job":{"status":{"completed":true},"outputs":{
            "71":{"mmh3_run":[{"number":58}]},
            "111":{"images":[\(descriptor)]}
        }}}
        """
        let image = Data([137, 80, 78, 71])
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(rejection, status: 400), .init(accepted), .init(history), .init(
                status: 200,
                headers: ["Content-Type": "image/png"],
                body: image
            ),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: folder,
            preferences: prefs,
            session: session,
            graphURL: folder.appending(path: "absent")
        )
        run.server = "https://render.invalid"
        run.render()
        await run.task?.value
        #expect(!run.hasPending && run.problem.contains("Unknown diffusion model"))
        try run.setValue(.bool(true), for: #require(run.field("gptImage")))
        try run.setValue(.string("An empty station"), for: #require(run.field("111.prompt")))
        run.render()
        await run.task?.value
        let plate = try #require(run.outputs.first)
        #expect(plate.pathExtension == "png" && !run.hasPending)
        #expect(run.value(forID: "15.run_number") == .int(58))
        #expect(try Data(contentsOf: plate) == image)
        #expect(run.problem.contains("without an assembled movie") && run.lastReport?
            .contains("Invalid model selection") == true)
    }
}
