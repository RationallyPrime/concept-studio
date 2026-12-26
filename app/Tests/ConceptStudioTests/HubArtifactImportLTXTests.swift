import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import Testing

extension HubArtifactImportTests {
    @Test func importsReopensAssignsAndFreezesVerifiedLTX25IdentityAdapter() async throws {
        let root = temporaryTestDirectory("ltx-f05-import")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)

        let ltxBytes = try Self.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
            "trigger_word": "nora_ltx",
        ])
        let wire = LTXHubFixture(files: [
            "nora_ltx.safetensors": ltxBytes,
            "config.yaml": Data("model:\n  base_model: Lightricks/LTX-2.5\nlora:\n  rank: 16\n".utf8),
        ])
        let client = HubClient(token: "fixture", transport: wire)
        let catalog = try await HubArtifactImport.catalog("artist/nora-ltx", client: client)
        #expect(catalog.commit == LTXHubFixture.sha)

        let prepared = try await HubArtifactImport.prepare(
            path: "nora_ltx.safetensors", kind: .adapter, catalog: catalog, client: client
        )
        defer { prepared.removeTemporaryFiles() }
        #expect(prepared.adapterModel == .ltx25)
        guard case let .adapter(_, detected, trigger) = prepared.payload else {
            Issue.record("Expected an LTX-2.5 adapter payload")
            return
        }
        #expect(detected == .ltx25 && trigger == "nora_ltx")
        #expect(throws: StudioError.self) {
            _ = try project.importHubArtifact(
                prepared, into: nil, name: "Nora", role: .character, variant: .fl2va, trigger: trigger,
                useSuggestedDescription: false
            )
        }

        let actor = try project.importHubArtifact(
            prepared, into: nil, name: "Nora", role: .character, variant: detected, trigger: trigger,
            useSuggestedDescription: false
        )
        let adapter = try #require(actor.hubAdapters.first)
        #expect(adapter.variant == .ltx25 && adapter.renderModel == .ltx25 && adapter.h3Variant == nil)
        #expect(adapter.trigger == "nora_ltx")
        #expect(adapter.source.commit == LTXHubFixture.sha && adapter.source.repo == "artist/nora-ltx")
        #expect(adapter.source.sha256 == Self.sha256Hex(ltxBytes))

        project = try ProductionProject.open(at: root)
        let reopenedActor = try #require(project.assets.first { $0.id == actor.id })
        #expect(reopenedActor.hubAdapters == [adapter])
        try Self.verifyLegacyH3Decoding()
        try await Self.verifyLTXFreezeAndTamperRestore(
            project: &project, actor: reopenedActor, adapter: adapter, prepared: prepared
        )
    }

    @Test func rejectsConditioningOnlyICLoRAsAndIncompatibleFamilies() throws {
        let dir = temporaryTestDirectory("ltx-f05-ic-rejections")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Conditioning-only IC-LoRA negative controls (Ingredients header, Hub repo, training_mode).
        let ingredientsByHeader = dir.appendingPathComponent("ingredients_header.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
            "reference_downscale_factor": "2",
        ]).write(to: ingredientsByHeader)
        try Self.expectICLoRARejection { _ = try HubImportedAdapter.inspect(ingredientsByHeader, metadata: []) }

        let ordinaryLTXFile = dir.appendingPathComponent("ordinary.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: ["base_model": "Lightricks/LTX-2.5"]).write(to: ordinaryLTXFile)
        try Self.expectICLoRARejection {
            _ = try HubImportedAdapter.inspectAdapter(
                ordinaryLTXFile, metadata: [],
                sourceRepo: "Lightricks/LTX-2.5-22b-IC-LoRA-Ingredients",
                sourcePath: "ltx-2.5-22b-ic-lora-ingredients.safetensors"
            )
        }
        try Self.expectICLoRARejection {
            _ = try HubImportedAdapter.inspect(
                ordinaryLTXFile, metadata: [.object(["training_mode": .string("v2v_ic_lora")])]
            )
        }
        try Self.expectICLoRARejection {
            _ = try HubImportedAdapter.inspect(
                ordinaryLTXFile, metadata: [.object(["conditioning_type": .string("ingredients")])]
            )
        }

        // Header-only training_mode=depth (direct and nested JSON) is rejected just like companion metadata.
        let depthHeader = dir.appendingPathComponent("depth_header.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
            "training_mode": "depth",
        ]).write(to: depthHeader)
        try Self.expectICLoRARejection { _ = try HubImportedAdapter.inspect(depthHeader, metadata: []) }

        let nestedDepthHeader = dir.appendingPathComponent("nested_depth_header.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
            "config": #"{"training_mode":"depth"}"#,
        ]).write(to: nestedDepthHeader)
        try Self.expectICLoRARejection { _ = try HubImportedAdapter.inspect(nestedDepthHeader, metadata: []) }

        // Older LTX versions, incompatible families, and mismatched metadata vs weights.
        let bareLTX = dir.appendingPathComponent("bare_ltx.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: [:]).write(to: bareLTX)
        for badMeta: JSONValue in [
            .object(["base_model": .string("Lightricks/LTX-2.3")]),
            .object(["checkpoint": .string("ltx-2-19b-dev.safetensors")]),
            .object(["model_path": .string("/workspace/models/ltx-2-19b-dev.safetensors")]),
            .object(["base_model": .string("black-forest-labs/FLUX.1-dev")]),
            .object(["base_model": .string("stabilityai/stable-diffusion-xl-base-1.0")]),
            .object(["base_model": .string("Wan-AI/Wan2.2-T2V-14B")]),
            .object(["model_variant": .string("fl2va")]),
        ] {
            #expect(throws: StudioError.self) {
                _ = try HubImportedAdapter.inspect(bareLTX, metadata: [badMeta])
            }
        }

        let h3File = dir.appendingPathComponent("h3.safetensors")
        try SafetensorsFile(tensors: Self.loraPair(
            "diffusion_model.blocks.20.adaln_proj.linear", input: 8, output: 96768
        )).serialized().write(to: h3File)
        #expect(throws: StudioError.self) {
            _ = try HubImportedAdapter.inspect(
                h3File, metadata: [.object(["base_model": .string("Lightricks/LTX-2.5")])]
            )
        }
        #expect(try HubImportedAdapter.inspectAdapter(bareLTX, metadata: []) == .init(model: .ltx25, variant: nil))
    }

    @Test func allowsIngredientsInTriggerOrOwnerAndKeepsH3PathIndependent() throws {
        let dir = temporaryTestDirectory("ltx-f05-ic-counterexamples")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let chefLTXFile = dir.appendingPathComponent("chef_ltx.safetensors")
        try Self.ltx25AdapterBytes(headerMetadata: [
            "base_model": "Lightricks/LTX-2.5",
            "trigger_word": "chef preparing ingredients",
        ]).write(to: chefLTXFile)
        #expect(try HubImportedAdapter.inspectAdapter(
            chefLTXFile, metadata: [],
            sourceRepo: "ingredients/chef-identity",
            sourcePath: "ingredients/chef_ltx.safetensors"
        ) == .init(model: .ltx25, variant: .ltx25))
        #expect(HubImportedAdapter.suggestedTrigger(file: chefLTXFile, metadata: []) == "chef preparing ingredients")

        let chefH3File = dir.appendingPathComponent("chef_h3.safetensors")
        try SafetensorsFile(
            metadata: [
                "trigger_word": "chef preparing ingredients",
                "training_mode": "depth",
            ],
            tensors: Self.loraPair("diffusion_model.blocks.20.adaln_proj.linear", input: 8, output: 96768)
        ).serialized().write(to: chefH3File)
        #expect(try HubImportedAdapter.inspectAdapter(
            chefH3File, metadata: [.object(["model_variant": .string("Ref2VA")])],
            sourceRepo: "ingredients/chef-h3",
            sourcePath: "ingredients/chef_h3.safetensors"
        ) == .init(model: .h3, variant: .ref2va))
    }

    @Test func rejectsBrokenPairsWrongShapesAndMixedKeysOnLTX25() throws {
        let dir = temporaryTestDirectory("ltx-f05-broken-pairs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let invalidTensors: [[String: SafetensorsTensor]] = [
            // Missing lora_B
            ["transformer.transformer_blocks.0.attn1.to_q.lora_A.weight": .init(
                dtype: "F32", shape: [4, 4096], data: Data(count: 4 * 4096 * 4)
            )],
            // Mismatched rank (4 vs 8)
            [
                "transformer.transformer_blocks.0.attn1.to_q.lora_A.weight": .init(
                    dtype: "F32", shape: [4, 4096], data: Data(count: 4 * 4096 * 4)
                ),
                "transformer.transformer_blocks.0.attn1.to_q.lora_B.weight": .init(
                    dtype: "F32", shape: [4096, 8], data: Data(count: 4096 * 8 * 4)
                ),
            ],
            // Wrong inner dim (2048 instead of 4096 on video attn1.to_q)
            Self.loraPair("transformer.transformer_blocks.0.attn1.to_q", input: 2048, output: 2048),
            // Out-of-range transformer block (48 >= 48)
            Self.loraPair("transformer.transformer_blocks.48.attn1.to_q", input: 4096, output: 4096),
            // Duplicate target across two prefixes
            Self.loraPair("transformer.transformer_blocks.0.attn1.to_q", input: 4096, output: 4096)
                .merging(Self.loraPair(
                    "diffusion_model.transformer_blocks.0.attn1.to_q", input: 4096, output: 4096
                )) { first, _ in first },
            // Mixed LTX-2.5 and H3 keys
            Self.loraPair("transformer.transformer_blocks.0.attn1.to_q", input: 4096, output: 4096)
                .merging(Self.loraPair(
                    "diffusion_model.blocks.0.attn.qkv_proj", input: 5376, output: 21504
                )) { first, _ in first },
        ]
        for (index, tensors) in invalidTensors.enumerated() {
            let badFile = dir.appendingPathComponent("broken_\(index).safetensors")
            try SafetensorsFile(
                metadata: ["base_model": "Lightricks/LTX-2.5"], tensors: tensors
            ).serialized().write(to: badFile)
            #expect(throws: StudioError.self) {
                _ = try HubImportedAdapter.inspect(badFile, metadata: [])
            }
        }
    }

    @Test func switchingModelsFlagsIncompatibleImportedAdapterBeforeSpending() async throws {
        let root = temporaryTestDirectory("ltx-f05-switch")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)

        let ltxBytes = try Self.ltx25AdapterBytes(headerMetadata: ["base_model": "Lightricks/LTX-2.5"])
        let h3Bytes = try SafetensorsFile(tensors: Self.loraPair(
            "diffusion_model.blocks.20.adaln_proj.linear", input: 8, output: 96768
        )).serialized()
        let h3Client = HubClient(token: "fixture", transport: LTXHubFixture(files: [
            "nora_h3.safetensors": h3Bytes,
            "run.json": Data(#"{"model_variant":"Ref2VA","triggers":["nora_h3"]}"#.utf8),
        ]))
        let h3Catalog = try await HubArtifactImport.catalog("artist/h3-only", client: h3Client)
        let prepH3 = try await HubArtifactImport.prepare(
            path: "nora_h3.safetensors", kind: .adapter, catalog: h3Catalog, client: h3Client
        )
        defer { prepH3.removeTemporaryFiles() }
        let actor = try project.importHubArtifact(
            prepH3, into: nil, name: "Nora", role: .character, variant: .ref2va, trigger: "nora_h3",
            useSuggestedDescription: false
        )
        let ltxClient = HubClient(token: "fixture", transport: LTXHubFixture(files: [
            "nora_ltx.safetensors": ltxBytes,
        ]))
        let ltxCatalog = try await HubArtifactImport.catalog("artist/ltx-only", client: ltxClient)
        let prepLTX = try await HubArtifactImport.prepare(
            path: "nora_ltx.safetensors", kind: .adapter, catalog: ltxCatalog, client: ltxClient
        )
        defer { prepLTX.removeTemporaryFiles() }
        let updatedActor = try project.importHubArtifact(
            prepLTX, into: actor.id, name: "", role: .character, variant: .ltx25, trigger: "nora_ltx",
            useSuggestedDescription: false
        )
        let h3Adapter = try #require(updatedActor.hubAdapters.first { $0.renderModel == .h3 })
        let ltxAdapter = try #require(updatedActor.hubAdapters.first { $0.renderModel == .ltx25 })
        // Picking the earlier file again means that file, not the one added last.
        #expect(prepH3.adapter(in: updatedActor) == h3Adapter && prepLTX.adapter(in: updatedActor) == ltxAdapter)

        var scene = try project.createScene(named: "Switch")
        scene.shots[0].setRenderModel(.ltx25)
        let ltxPlan = ShotPlan(
            writtenShot: "nora_ltx turns toward the lamp.",
            routes: [ShotRoute(slug: updatedActor.slug, method: .adapter, importedAdapterID: ltxAdapter.id)]
        )
        #expect(project.routeIssues(scene: scene, shot: scene.shots[0], plan: ltxPlan) { _ in
            throw CancellationError()
        }.isEmpty)

        // Switching from LTX-2.5 to H3 flags the LTX imported adapter before spending.
        scene.shots[0].setRenderModel(.h3)
        let h3Issues = project.routeIssues(scene: scene, shot: scene.shots[0], plan: ltxPlan) { _ in
            throw CancellationError()
        }
        #expect(h3Issues.first?.contains("LTX-2.5") == true)
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: ltxPlan, catalog: .bundled()
            ) { _ in throw CancellationError() }
        }

        // Switching back to LTX-2.5 with the H3 adapter selected flags it and drops its trigger.
        scene.shots[0].setRenderModel(.ltx25)
        let badH3Plan = ShotPlan(
            writtenShot: "Nora turns toward the lamp.",
            routes: [ShotRoute(slug: updatedActor.slug, method: .adapter, importedAdapterID: h3Adapter.id)]
        )
        let ltxIssues = project.routeIssues(scene: scene, shot: scene.shots[0], plan: badH3Plan) { _ in
            throw CancellationError()
        }
        #expect(ltxIssues.first?.contains("for H3 (Ref2VA)") == true)
        let facts = try project.ltxPromptFacts(
            scene: scene, shot: scene.shots[0], plan: badH3Plan, catalog: .bundled()
        )
        #expect(facts.cast?.first?.trigger == nil)
        await #expect(throws: StudioError.self) {
            _ = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: badH3Plan, catalog: .bundled()
            ) { _ in throw CancellationError() }
        }
    }

    private static func verifyLegacyH3Decoding() throws {
        let legacyJSON = Data("""
        {"id":"\(UUID().uuidString)","source":{"kind":"model","repo":"artist/h3","commit":"\(LTXHubFixture.sha)",
         "path":"h3.safetensors","sha256":"\(String(repeating: "b", count: 64))"},"variant":"fl2va","trigger":"old"}
        """.utf8)
        let decoded = try JSONDecoder().decode(HubImportedAdapter.self, from: legacyJSON)
        #expect(decoded.variant == .fl2va && decoded.renderModel == .h3 && decoded.h3Variant == .fl2va)
    }

    private static func verifyQueue(_ take: TakeRecord, in project: ProductionProject, file: URL) async throws {
        let bytes = try Data(contentsOf: file)
        let input = try #require(take.inputs.first)
        let origin = try #require(input.hubSources?.first)
        let wire = LTXHubFixture(files: [origin.path: bytes])
        let hub = RenderHub(token: "hf_offline_fixture", transport: wire)
        let original = try take.ltxPayload(in: project.directory)
        var pinned = take
        let payload = try await pinned.pinLTXIdentity(original, hub: hub)
        #expect(pinned.execution.hubFiles?[input.digest]?.sha256 == input.digest)
        let adapter = try #require(payload["adapter"]?.objectValue)
        #expect(adapter["url"]?
            .stringValue == "https://huggingface.co/artist/nora-ltx/resolve/\(origin.commit)/\(origin.path)")
        let client = RunPodServerless(key: "offline", transport: wire, render: .ltx25)
        let sent = try JSONValue.object(client.submission(payload)).pythonDumpsData()
        #expect(sent.range(of: Data("hf_offline_fixture".utf8)) == nil)
        try RunPodServerlessTests.validateWithWorker(sent, in: project.directory)
        var replay = try project.replay(pinned)
        let replayInput = try replay.ltxPayload(in: project.directory)
        let repeated = try await replay.pinLTXIdentity(replayInput, hub: hub)
        #expect(repeated["adapter"] == payload["adapter"])
        #expect(repeated["graph"]?.objectValue?["adapter0"] == payload["graph"]?.objectValue?["adapter0"])
        var unpinned = take
        unpinned.inputs[0].hubSources = [.init(
            kind: .model, repo: origin.repo, commit: "main", path: origin.path, sha256: input.digest
        )]
        #expect(throws: StudioError.self) { try unpinned.ltxPayload(in: project.directory) }
        let denied = RenderHub(token: "denied", transport: wire)
        await #expect(throws: RenderHubUnreadable.self) { try await pinned.pinLTXIdentity(original, hub: denied) }
        var wrong = take
        wrong.inputs[0].strength = 0.3
        #expect(throws: StudioError.self) { try wrong.ltxPayload(in: project.directory) }
        try Data("changed".utf8).write(to: file)
        #expect(throws: StudioError.self) { try take.ltxPayload(in: project.directory) }
        try bytes.write(to: file)
    }

    private static func verifyLTXFreezeAndTamperRestore(
        project: inout ProductionProject,
        actor: ProductionAsset,
        adapter: HubImportedAdapter,
        prepared: HubArtifactImport
    ) async throws {
        var ltxRoute = project.defaultRoute(for: actor.slug, model: .ltx25)
        #expect(ltxRoute.method == .adapter && ltxRoute.importedAdapterID == adapter.id)
        ltxRoute.strength = 0.75
        #expect(project.defaultRoute(for: actor.slug, model: .h3).importedAdapterID == nil)

        var scene = try project.createScene(named: "Hallway")
        scene.shots[0].setRenderModel(.ltx25)
        let shot = scene.shots[0]
        let plan = ShotPlan(writtenShot: "nora_ltx steps into the bright corridor.", routes: [ltxRoute])
        let facts = try project.ltxPromptFacts(scene: scene, shot: shot, plan: plan, catalog: .bundled())
        #expect(facts.cast?.first?.trigger == "nora_ltx")

        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled()
        ) { _ in
            Issue.record("An imported LTX adapter must not resolve a training folder")
            throw CancellationError()
        }
        let frozenAdapter = try #require(take.inputs.first { $0.role == "adapter" })
        #expect(frozenAdapter.checkpointVerified == true)
        #expect(frozenAdapter.digest == adapter.source.sha256 && frozenAdapter.strength == 0.75)
        #expect(frozenAdapter.hubSources == [adapter.source])
        let retainedURL = project.directory.appendingPathComponent(frozenAdapter.retainedPath)
        #expect(try RunArtifacts.sha256(of: retainedURL) == adapter.source.sha256)

        let loraNode = try #require(take.request.graph["adapter0"]?.objectValue)
        #expect(loraNode["class_type"]?.stringValue == "LoraLoaderModelOnly")
        let loraInputs = try #require(loraNode["inputs"]?.objectValue)
        #expect(loraInputs["model"] == .array([.string("model"), .int(0)]))
        #expect(loraInputs["lora_name"]?.stringValue == "nora_ltx.safetensors")
        #expect(loraInputs["strength_model"]?.doubleValue == 0.75)
        let guiderInputs = try #require(take.request.graph["guider"]?.objectValue?["inputs"]?.objectValue)
        #expect(guiderInputs["model"] == .array([.string("adapter0"), .int(0)]))

        try await verifyQueue(take, in: project, file: retainedURL)
        let stored = project.directory.appendingPathComponent(adapter.relativePath)
        try Data("tampered bytes".utf8).write(to: stored)
        #expect(throws: StudioError.self) {
            _ = try project.freezeRoutes([ltxRoute], model: .ltx25) { _ in throw CancellationError() }
        }
        let restored = try project.importHubArtifact(
            prepared, into: actor.id, name: "", role: .character, variant: .ltx25, trigger: "nora_ltx",
            useSuggestedDescription: false
        )
        #expect(restored.hubAdapters == [adapter])
        #expect(try RunArtifacts.sha256(of: stored) == adapter.source.sha256)
    }

    private static func expectICLoRARejection(_ body: () throws -> Void) throws {
        do {
            try body()
            Issue.record("Expected conditioning-only IC-LoRA to be rejected")
        } catch {
            #expect(error.localizedDescription.contains("conditioning-only IC-LoRA"))
        }
    }

    private static func ltx25AdapterBytes(headerMetadata: [String: String]) throws -> Data {
        var tensors = Self.loraPair("transformer.transformer_blocks.0.attn1.to_q", input: 4096, output: 4096)
        tensors.merge(
            Self.loraPair("diffusion_model.transformer_blocks.0.ff.net.0.proj", input: 4096, output: 16384)
        ) { first, _ in first }
        tensors.merge(
            Self.loraPair("base_model.model.transformer_blocks.12.audio_attn1.to_q", input: 2048, output: 2048)
        ) { first, _ in first }
        tensors.merge(
            Self.loraPair("lora_unet_transformer_blocks_47_audio_to_video_attn_to_q", input: 4096, output: 2048)
        ) { first, _ in first }
        tensors["transformer.transformer_blocks.0.attn1.to_q.alpha"] = .init(
            dtype: "F32", shape: [], data: Data(count: 4)
        )
        return try SafetensorsFile(metadata: headerMetadata, tensors: tensors).serialized()
    }

    private static func loraPair(_ stem: String, input: Int, output: Int) -> [String: SafetensorsTensor] {
        [
            stem + ".lora_A.weight": .init(dtype: "F32", shape: [2, input], data: Data(count: 8 * input)),
            stem + ".lora_B.weight": .init(dtype: "F32", shape: [output, 2], data: Data(count: output * 8)),
        ]
    }

    private static func sha256Hex(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }
}

private actor LTXHubFixture: HTTPDownloadTransport {
    static let sha = String(repeating: "c", count: 40)
    let files: [String: Data]

    init(files: [String: Data]) {
        self.files = files
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = try #require(request.url?.path)
        if path.hasSuffix("/revision/" + Self.sha) {
            let rows = files.map { name, bytes -> JSONValue in
                let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                return .object([
                    "rfilename": .string(name), "size": .int(bytes.count), "lfs": .object(["sha256": .string(digest)]),
                ])
            }
            return HTTPResponse(status: 200, body: JSONValue.object([
                "sha": .string(Self.sha), "siblings": .array(rows),
            ]).pythonDumpsData())
        }
        if request.httpMethod == "HEAD", request.value(forHTTPHeaderField: "Authorization") == "Bearer denied" {
            return HTTPResponse(status: 403, body: Data())
        }
        if path.hasSuffix("/revision/main") {
            return HTTPResponse(status: 200, body: JSONValue.object(["sha": .string(Self.sha)]).pythonDumpsData())
        }
        if path.hasSuffix("/tree/" + Self.sha) {
            let tree = files.map { name, data in
                let oid = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                return JSONValue.object([
                    "path": .string(name), "type": .string("file"), "oid": .string(oid),
                    "size": .int(data.count),
                ])
            }
            return HTTPResponse(status: 200, body: JSONValue.array(tree).pythonDumpsData())
        }
        return try HTTPResponse(status: 200, body: file(at: path))
    }

    func download(_ request: URLRequest, to destination: URL) async throws -> Int {
        let path = try #require(request.url?.path)
        try file(at: path).write(to: destination)
        return 200
    }

    private func file(at path: String) throws -> Data {
        let split = try #require(path.range(of: "/resolve/" + Self.sha + "/"))
        return try #require(files[String(path[split.upperBound...])])
    }
}
