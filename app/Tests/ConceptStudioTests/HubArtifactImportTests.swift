import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import ShotsMedia
import Testing

@Suite("Hugging Face project artifacts")
struct HubArtifactImportTests {
    private static let sha = String(repeating: "a", count: 40)

    @Test func parsesRepositoryAndFileLinks() throws {
        let model = try HubArtifactLocation("artist/lora")
        #expect(model.kind == .model && model.repo.id == "artist/lora" && model.revision == "main")
        let file = try HubArtifactLocation("https://huggingface.co/datasets/artist/pack/blob/v1/room/receipt.json")
        #expect(file.kind == .dataset && file.revision == "v1" && file.file == "room/receipt.json")
        #expect(throws: HubError.self) { try HubArtifactLocation("https://example.com/artist/pack") }
        #expect(throws: HubError.self) {
            try HubArtifactLocation("https://huggingface.co/artist/pack/blob/main/%2e%2e/file.safetensors")
        }
    }

    @Test func importsPinnedAdapterAndFreezesWithAnImportedRefPack() async throws {
        let root = temporaryTestDirectory("mixed-import")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let original = temporaryTestDirectory("hub-source")
        defer { try? FileManager.default.removeItem(at: original) }
        let source = try writeTestRefPackBuild(
            in: original, slug: "room", name: "Room", role: .location,
            description: "A room with tall windows.", includeAudio: true
        )
        var files: [String: Data] = try [
            "actor.safetensors": Self.adapterBytes(width: 8),
            "run.json": Data(#"{"model_variant":"Ref2VA","triggers":["Lena"]}"#.utf8),
            "room/receipt.json": Data(contentsOf: source.buildDirectory.appendingPathComponent("receipt.json")),
        ]
        for artifact in source.receipt.artifacts {
            files["room/" + artifact.path] = try Data(contentsOf: source.buildDirectory
                .appendingPathComponent(artifact.path))
        }
        let wire = FixtureHub(files: files)
        let client = HubClient(token: "fixture", transport: wire)
        let catalog = try await HubArtifactImport.catalog("artist/assets", client: client)
        #expect(catalog.commit == Self.sha)
        let preparedAdapter = try await HubArtifactImport.prepare(
            path: "actor.safetensors", kind: .adapter, catalog: catalog, client: client
        )
        defer { preparedAdapter.removeTemporaryFiles() }
        guard case let .adapter(_, variant, trigger) = preparedAdapter.payload else {
            Issue.record("Expected an adapter")
            return
        }
        #expect(variant == .ref2va && trigger == "Lena")
        let actor = try project.importHubArtifact(
            preparedAdapter, into: nil, name: "Lena", role: .character, variant: variant, trigger: trigger,
            useSuggestedDescription: false
        )
        let adapter = try #require(actor.hubAdapters.first)
        #expect(adapter.source.commit == Self.sha && adapter.source.repo == "artist/assets")
        #expect(try adapter.source.sha256 == Self.digest(#require(files["actor.safetensors"])))
        try Self.checkAdapterRestore(&project, actor: actor, adapter: adapter, prepared: preparedAdapter)

        let preparedPack = try await HubArtifactImport.prepare(
            path: "room/receipt.json", kind: .refPack, catalog: catalog, client: client
        )
        defer { preparedPack.removeTemporaryFiles() }
        let room = try project.importHubArtifact(
            preparedPack, into: nil, name: "Room", role: .location, variant: nil, trigger: "",
            useSuggestedDescription: false
        )
        _ = try project.importHubArtifact(
            preparedPack, into: room.id, name: "Room", role: .location, variant: nil, trigger: "",
            useSuggestedDescription: false
        )
        project = try .open(at: root)
        #expect(project.assets.first { $0.id == room.id }?.description == "A room with tall windows.")
        #expect(project.refPackBuilds(slug: room.slug).count == 1)
        let build = try #require(project.refPackBuilds(slug: room.slug).first)
        #expect(build.receipt.description.isEmpty)
        #expect(build.hasRefPackAudio)
        let receiptJSON = try JSONValue(parsing: Data(
            contentsOf: build.buildDirectory.appendingPathComponent("receipt.json")
        ))
        #expect(receiptJSON.objectValue?["hub_sources"]?.arrayValue?.count == 2)

        let actorRoute = project.defaultRoute(for: actor.slug)
        let roomRoute = project.defaultRoute(for: room.slug)
        #expect(actorRoute.importedAdapterID == adapter.id)
        #expect(project.adapterVariantWarning(for: actorRoute, takeVariant: .fl2va)?.contains("Ref2VA") == true)
        #expect(project.adapterVariantWarning(for: actorRoute, takeVariant: .ref2va) == nil)
        let inputs = try project.freezeRoutes([actorRoute, roomRoute]) { _ in
            Issue.record("An imported adapter must not resolve a training folder")
            throw CancellationError()
        }
        let weights = try #require(inputs.first { $0.role == "adapter" })
        #expect(weights.checkpointVerified == true && weights.digest == adapter.source.sha256)
        #expect(weights.hubSources == [adapter.source])
        let pack = try #require(inputs.first { $0.role == "refpack" })
        #expect(pack.hubSources?.count == 2)
        #expect(Set(pack.hubSources?.map(\.sha256) ?? []) == Set(pack.bundleLayout?.parts.values.map(\.digest) ?? []))
        #expect(await wire.requests.allSatisfy { $0.contains(Self.sha) || $0.hasSuffix("/revision/main") })

        try Self.checkMixedGraph(in: &project, routes: [actorRoute, roomRoute], inputs: inputs, text: room.description)
    }

    private static func checkAdapterRestore(
        _ project: inout ProductionProject, actor: ProductionAsset, adapter: HubImportedAdapter,
        prepared: HubArtifactImport
    ) throws {
        let stored = project.directory.appendingPathComponent(adapter.relativePath)
        try FileManager.default.removeItem(at: stored)
        for _ in 0 ..< 2 {
            let again = try project.importHubArtifact(
                prepared, into: actor.id, name: "", role: .character, variant: adapter.variant,
                trigger: adapter.trigger,
                useSuggestedDescription: false
            )
            #expect(again.hubAdapters == [adapter])
            #expect(try RunArtifacts.sha256(of: stored) == adapter.source.sha256)
            try Data("invalid local copy".utf8).write(to: stored)
        }
        _ = try project.importHubArtifact(
            prepared, into: actor.id, name: "", role: .character, variant: adapter.variant, trigger: adapter.trigger,
            useSuggestedDescription: false
        )
    }

    private static func checkMixedGraph(
        in project: inout ProductionProject, routes: [ShotRoute], inputs: [TakeInput], text: String
    ) throws {
        let scene = try project.createScene(named: "Studio")
        let shot = scene.shots[0]
        let plan = ShotPlan(writtenShot: "Lena crosses the room.", routes: routes)
        let context = try project.renderContext(scene: scene, shot: shot, plan: plan)
        let request = try plan.request(
            for: shot, id: UUID(), seed: 9, inputs: inputs, graph: .bundled(), referenceMap: context.references
        )
        #expect(request.controls["41.unet_name"]?.stringValue == ShotPlan.referenceCheckpoint)
        #expect(request.controls["35.reference_sections"]?.stringValue?.contains(text) == true)
    }

    @Test func rejectsFullBaseAndImageAdapters() throws {
        let folder = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("adapter.safetensors")
        try Self.adapterBytes(width: 2688).write(to: file)
        #expect(throws: StudioError.self) { try HubImportedAdapter.inspect(file, metadata: []) }

        try Self.adapterBytes(width: 8).write(to: file)
        #expect(try HubImportedAdapter.inspect(file, metadata: []) == nil)
        #expect(throws: StudioError.self) {
            try HubImportedAdapter.inspect(file, metadata: [.object(["pipeline_tag": .string("text-to-image")])])
        }
        #expect(try HubImportedAdapter.inspect(file, metadata: [
            .object(["model": .object(["model_kwargs": .object(["partition": .string("fl2va_pruned")])])]),
        ]) == .fl2va)
    }

    /// H3 video and H3 Image have the same layer sizes. Only what the adapter says about itself separates them.
    @Test func onlyAnAdapterThatNamesH3ImageAndFitsItIsAcceptedForPictures() throws {
        let folder = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("adapter.safetensors")
        let attention = Self.pair("diffusion_model.blocks.0.attn.qkv_proj", input: 5376, output: 21504)
        let card: [JSONValue] = [.object(["base_model": .string("Comfy-Org/MiniMax-H3-Image")])]
        func inspect(
            _ extra: [String: SafetensorsTensor] = [:], header: [String: String] = [:], card: [JSONValue] = []
        ) throws -> HubImportedAdapter.Inspection {
            try SafetensorsFile(metadata: header, tensors: attention.merging(extra) { first, _ in first })
                .serialized().write(to: file)
            return try HubImportedAdapter.inspectAdapter(file, metadata: card)
        }
        let image = HubImportedAdapter.Inspection(model: .h3Image, variant: .h3Image)
        #expect(try inspect(card: card) == image)
        #expect(try inspect(header: ["ss_base_model_version": "minimax_h3_image"]) == image)
        #expect(try inspect().model == .h3)
        // The file says video, its page says pictures.
        #expect(throws: StudioError.self) { try inspect(header: ["ss_base_model_version": "minimax_h3"], card: card) }
        // Trained on the full model, or on layers the image model doesn't have.
        let full = Self.pair("diffusion_model.blocks.0.adaln_proj.linear", input: 2688, output: 96768)
        #expect(throws: StudioError.self) { try inspect(full, card: card) }
        let sound = Self.pair("diffusion_model.audio_patch_proj", input: 32, output: 5376)
        #expect(try inspect(sound).model == .h3)
        #expect(throws: StudioError.self) { try inspect(sound, card: card) }
    }

    @Test func aRefusalSuggestsAnH3ImageAdapterOnlyWhenPicturesCanUseIt() throws {
        let folder = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("adapter.safetensors")
        try Self.adapterBytes(width: 8).write(to: file)
        for card in ["black-forest-labs/FLUX.1-dev", "text-to-image"] {
            for ready in [false, true] {
                #expect {
                    try HubImportedAdapter.inspectAdapter(
                        file, metadata: [.object(["base_model": .string(card), "pipeline_tag": .string(card)])],
                        loadsAdapters: ready
                    )
                } throws: {
                    $0.localizedDescription.contains("Choose an H3 video, H3 Image or LTX-2.5") == ready
                }
            }
        }
    }

    @Test(arguments: [false, true]) @MainActor
    func theImportSheetSaysWhenPicturesCanNotUseTheAdapter(ready: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        let session = makeTestSession()
        session.production = project
        let wire = try FixtureHub(files: ["nora.safetensors": SafetensorsFile(
            metadata: ["ss_base_model_version": "minimax_h3_image"],
            tensors: Self.pair("diffusion_model.blocks.0.attn.qkv_proj", input: 5376, output: 21504)
        ).serialized()])
        let controls = ShotControls(content: HubArtifactImportSheet(
            session: session, project: project, start: .init(repo: "artist/nora"), transport: wire
        ) { _, _ in }.environment(\.stillWorkerLoadsAdapters, ready))
        defer { controls.close() }
        try await controls.press("Inspect file")
        try await controls.requireText("Trained for")
        #expect(controls.containsText("Studio’s pictures can’t use H3 Image adapters yet.") == !ready)
    }

    @Test func checksEveryPairAgainstThePrunedCheckpoint() throws {
        let folder = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("adapter.safetensors")
        let stem = "diffusion_model.blocks.0.attn.qkv_proj"
        try SafetensorsFile(tensors: Self.pair(stem, input: 2, output: 3)).serialized().write(to: file)
        #expect(throws: StudioError.self) { try HubImportedAdapter.inspect(file, metadata: []) }

        let attention = Self.pair(stem, input: 5376, output: 21504)
        try SafetensorsFile(tensors: attention).serialized().write(to: file)
        #expect(try HubImportedAdapter
            .inspect(file, metadata: [.object(["base_model": .string("h3-fl2va")])]) == .fl2va)
        #expect(throws: StudioError.self) {
            try HubImportedAdapter.inspect(
                file,
                metadata: [.object(["base_model": .string("black-forest-labs/FLUX.1-dev")])]
            )
        }
        let fullAdaLN = Self.pair(
            "lora_unet_blocks_20_adaln_proj_linear", input: 2688, output: 96768, suffix: ".default.weight"
        )
        try SafetensorsFile(tensors: attention.merging(fullAdaLN) { first, _ in first }).serialized().write(to: file)
        #expect(throws: StudioError.self) { try HubImportedAdapter.inspect(file, metadata: []) }
    }

    @Test func standalonePackSuggestsTextWithoutReplacingTheAsset() async throws {
        let original = temporaryTestDirectory("standalone-refpack")
        let root = temporaryTestDirectory("destination")
        defer {
            try? FileManager.default.removeItem(at: original)
            try? FileManager.default.removeItem(at: root)
        }
        let source = try writeTestRefPackBuild(in: original, slug: "room", name: "Room", role: .location)
        let url = try #require(source.artifactURL(for: .refpackVisual))
        var pack = try SafetensorsFile.read(from: Data(contentsOf: url))
        let meta = try #require(pack.metadata[ReferenceAssetSafetensors.refPackMetaKey])
        var manifest = try #require(JSONValue(parsing: meta).objectValue)
        manifest["description"] = .string("Suggested walls.")
        pack.metadata[ReferenceAssetSafetensors.refPackMetaKey] = JSONValue.object(manifest).pythonDumps()
        let wire = try FixtureHub(files: ["room.safetensors": pack.serialized()])
        let client = HubClient(token: nil, transport: wire)
        let catalog = try await HubArtifactImport.catalog(
            "https://huggingface.co/datasets/artist/sets/resolve/main/room.safetensors", client: client
        )
        let prepared = try await HubArtifactImport.prepare(
            path: "room.safetensors", kind: .refPack, catalog: catalog, client: client
        )
        defer { prepared.removeTemporaryFiles() }
        var project = try ProductionProject.create(at: root)
        var asset = project.newAsset(name: "Room", role: .location)
        asset.description = "Reviewed walls."
        try project.storeAsset(asset)
        let updated = try project.importHubArtifact(
            prepared, into: asset.id, name: "", role: .reference, variant: nil, trigger: "",
            useSuggestedDescription: false
        )
        #expect(updated.description == "Reviewed walls.")
        #expect(project.refPackBuilds(slug: asset.slug).first?.description.isEmpty == true)
    }

    private static func adapterBytes(width: Int) throws -> Data {
        try SafetensorsFile(tensors: pair(
            "diffusion_model.blocks.20.adaln_proj.linear", input: width, output: 96768
        )).serialized()
    }

    static func pair(
        _ stem: String, input: Int, output: Int, suffix: String = ".weight"
    ) -> [String: SafetensorsTensor] {
        [
            stem + ".lora_A" + suffix: .init(dtype: "F32", shape: [2, input], data: Data(count: 8 * input)),
            stem + ".lora_B" + suffix: .init(dtype: "F32", shape: [output, 2], data: Data(count: output * 8)),
        ]
    }

    private static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private actor FixtureHub: HTTPDownloadTransport {
        let files: [String: Data]
        private(set) var requests: [String] = []

        init(files: [String: Data]) {
            self.files = files
        }

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            let path = try #require(request.url?.path)
            requests.append(path)
            if path.hasSuffix("/revision/main") {
                return HTTPResponse(status: 200, body: JSONValue.object(["sha": .string(sha)]).pythonDumpsData())
            }
            if path.hasSuffix("/tree/" + sha) {
                let tree = files.map { name, data in
                    JSONValue.object([
                        "path": .string(name), "type": .string("file"), "oid": .string(digest(data)),
                        "size": .int(data.count),
                    ])
                }
                return HTTPResponse(status: 200, body: JSONValue.array(tree).pythonDumpsData())
            }
            return try HTTPResponse(status: 200, body: file(at: path))
        }

        func download(_ request: URLRequest, to destination: URL) async throws -> Int {
            let path = try #require(request.url?.path)
            requests.append(path)
            try file(at: path).write(to: destination)
            return 200
        }

        private func file(at path: String) throws -> Data {
            let split = try #require(path.range(of: "/resolve/" + sha + "/"))
            return try #require(files[String(path[split.upperBound...])])
        }
    }
}
