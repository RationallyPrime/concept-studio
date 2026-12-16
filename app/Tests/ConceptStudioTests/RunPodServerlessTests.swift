import ConceptCore
@testable import ConceptStudio
import Foundation
import ShotsMedia
import Testing

/// A Runpod control plane that answers by method and path and records every request.
private actor RunPodWire: HTTPTransport {
    private(set) var requests: [(method: String, path: String, body: JSONObject?)] = []
    private let replies: [String: (Int, String)]

    init(_ replies: [String: (Int, String)]) {
        self.replies = replies
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let path = request.url!.host! + request.url!.path
        let body = try request.httpBody.map { try JSONValue(parsing: $0).objectValue ?? [:] }
        requests.append((method, path, body))
        let (status, text) = replies["\(method) \(path)"] ?? (500, "{\"error\": \"unexpected \(method) \(path)\"}")
        return HTTPResponse(status: status, body: Data(text.utf8))
    }
}

@MainActor struct RunPodServerlessTests {
    private let image = "ghcr.io/rationallyprime/concept-studio-refpack-serverless:test"

    @Test(arguments: H3VideoVariant.allCases.map(ServerlessRenderRoute.h3))
    func unsupportedSamplingCannotReachTheQueue(route: ServerlessRenderRoute) async throws {
        let wire = RunPodWire([:])
        let client = RunPodServerless(key: "key", transport: wire, render: route)
        let endpoint = RunPodServerless.Endpoint(endpointID: "queue", templateID: "template", image: image)
        let graph = try H3CockpitGraph.bundled()
        for (field, value) in [("sampler", "res_2s"), ("scheduler", "beta57")] {
            let nodes = try graph.prompt(for: graph.defaults, overrides: [
                .init(node: "49", input: "preset." + field): .string(value),
            ])
            do {
                _ = try await client.submit(["graph": .object(nodes)], to: endpoint)
                Issue.record("Submitted an unsupported \(field)")
            } catch {
                #expect(error.localizedDescription.contains(value))
                #expect(error.localizedDescription.contains("RES4LYF"))
            }
        }
        #expect(await wire.requests.isEmpty)
    }

    @Test(arguments: H3VideoVariant.allCases.map(ServerlessRenderRoute.h3))
    func renderEndpointsUseTheCorrectSnapshotAndBoundedWorker(route: ServerlessRenderRoute) async throws {
        let wire = RunPodWire([
            "POST api.runpod.io/v2/templates": (200, #"{"id":"template"}"#),
            "POST api.runpod.io/graphql": (200, #"{"data":{"saveEndpoint":{"id":"queue"}}}"#),
            "POST api.runpod.ai/v2/queue/run": (200, #"{"id":"take"}"#),
        ])
        let client = RunPodServerless(key: "key", transport: wire, render: route)
        let endpoint = try await client.ensureEndpoint(nil, image: H3VideoVariant.renderImage)
        _ = try await client.submit(["graph": .object([:])], to: endpoint)
        let requests = await wire.requests
        #expect(requests[0].body?["env"]?.objectValue == route.environment)
        #expect(route.environment["RENDER_REVISION"]?.stringValue == route.revision)
        #expect(route.environment["HF_TOKEN"]?.stringValue == PodSecrets.reference(H3VideoVariant.secret))
        let input = try #require(requests[1].body?["variables"]?.objectValue?["input"]?.objectValue)
        #expect(input["workersMin"] == .int(0) && input["workersMax"] == .int(1))
        #expect(input["idleTimeout"] == .int(5))
        #expect(input["gpuIds"] == .string("BLACKWELL_96"))
        #expect(input["modelReferences"] == .array([.string(route.reference)]))
        #expect(input["executionTimeoutMs"] == .int(900_000))
        #expect(requests[2].body?["policy"]?.objectValue?["executionTimeout"] == .int(900_000))
        #expect(requests[2].body?["policy"]?.objectValue?["ttl"] == .int(1_860_000))
        #expect(ServerlessRenderRoute.fl2va.reference != ServerlessRenderRoute.ref2va.reference)
    }

    @Test func hubResolutionMatchesOnlyTheFrozenDigestAndChecksThePinnedPath() async throws {
        let digest = String(repeating: "b", count: 64)
        let revision = String(repeating: "1", count: 40)
        let wire = RunPodWire([
            "GET huggingface.co/api/models/me/room": (200, """
            {"sha":"\(revision)","siblings":[
              {"rfilename":"room.safetensors","size":4,"lfs":{"sha256":"old"}},
              {"rfilename":"my room.safetensors","size":7,"lfs":{"sha256":"\(digest)"}}]}
            """),
            "HEAD huggingface.co/me/room/resolve/\(revision)/my room.safetensors": (200, ""),
        ])
        let hub = RenderHub(token: "key", transport: wire)
        let files = try await hub.resolve([digest], repositories: ["me/room"])
        #expect(files[digest]?.bytes == 7)
        #expect(files[digest]?.url == "https://huggingface.co/me/room/resolve/\(revision)/my%20room.safetensors")
        await #expect(throws: StudioError.self) {
            try await hub.resolve(["missing"], repositories: ["me/room"])
        }
        let paths = await wire.requests.map(\.path)
        #expect(paths.count == 3 && paths.allSatisfy { $0.hasPrefix("huggingface.co/") })
    }

    @Test func anImportKeepsItsExactPathEvenWithDuplicateBlobs() async throws {
        let sha = String(repeating: "2", count: 64)
        let pin = HubArtifactOrigin(
            kind: .dataset,
            repo: "user/sets",
            commit: String(repeating: "a", count: 40),
            path: "sets/room.safetensors",
            sha256: sha
        )
        let wire = RunPodWire([
            "GET huggingface.co/api/datasets/user/sets/revision/\(pin.commit)": (200, """
            {"sha":"\(pin.commit)","siblings":[
            {"rfilename":"other.safetensors","size":42,"lfs":{"sha256":"\(sha)"}},
            {"rfilename":"sets/room.safetensors","size":42,"lfs":{"sha256":"\(sha)"}}]}
            """),
            "HEAD huggingface.co/datasets/user/sets/resolve/\(pin.commit)/sets/room.safetensors": (200, ""),
        ])
        let hub = RenderHub(token: "read", transport: wire)
        let files = try await hub.resolve([sha], repositories: [], origins: [pin])
        #expect(files[sha]?.url.hasSuffix("/sets/room.safetensors") == true)
        #expect(await wire.requests.count == 2)
    }

    @Test func publishingTokenCannotBecomeAWorkerSecret() async {
        let wire = RunPodWire([
            "GET huggingface.co/api/whoami-v2": (200, #"{"auth":{"accessToken":{"role":"write"}}}"#),
        ])
        await #expect(throws: StudioError.self) {
            try await RenderHub(token: "key", transport: wire).checkAccess(.fl2va)
        }
        #expect(await wire.requests.count == 1)
    }

    @Test func sceneLayoutAndAdapterAreBoundWithoutSendingAnyOfTheirTensorBytes() throws {
        let id = UUID()
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(
            for: .init(scene: "A train arrives.", seconds: 5, shotCount: 1, seed: 4),
            stage: .generateOnly, branches: [.manualPrompts],
            overrides: [
                .init(node: "35", input: "shots_json"): .string(#"[{"text":"A train arrives.","seconds":5}]"#),
                .init(node: "41", input: "unet_name"): .string(ShotPlan.referenceCheckpoint),
                .init(
                    node: "35",
                    input: "reference_sections"
                ): .string("subject_definitions: A station in <Picture 1>."),
            ]
        )
        let sha = String(repeating: "1", count: 64)
        let ref = String(repeating: "2", count: 64)
        let bundle = String(repeating: "3", count: 64)
        var take = TakeRecord(
            takeID: id, shotID: "train", sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 4, expectedFrameCount: 124, graph: nodes),
            inputs: [
                TakeInput(
                    role: "adapter",
                    slot: "actor",
                    strength: 0.7,
                    socket: CockpitLoRAValues.rows,
                    digest: sha,
                    retainedPath: "unused"
                ),
                TakeInput(
                    role: "refpack",
                    slot: "station",
                    socket: .init(node: "192", input: "item_1"),
                    digest: bundle,
                    retainedPath: "unused",
                    bundleLayout: SceneBundleLayout(
                        header: Data([1, 2]),
                        parts: ["target": .init(digest: ref, key: "source")]
                    )
                ),
            ]
        )
        let pins = Dictionary(uniqueKeysWithValues: [sha, ref].map {
            (
                $0,
                RenderHubFile(
                    url: "https://huggingface.co/me/repo/resolve/\(String(repeating: "0", count: 40))/\($0)",
                    sha256: $0,
                    bytes: 1_000_000_000
                )
            )
        })
        #expect(take.requiredHubDigests == [sha, ref])
        let payload = try take.prepareHubTake(files: pins, directory: FileManager.default.temporaryDirectory)
        #expect(try H3VideoVariant(graph: take.request.graph) == .ref2va)
        #expect(take.inputs.first?.stagedName == "conceptstudio/\(sha).safetensors")
        let assets = try #require(payload["assets"]?.objectValue)
        let scene = assets["conceptstudio/\(bundle).references.safetensors"]?.objectValue
        #expect(scene?["sources"]?.objectValue?[ref] == pins[ref]?.value)
        #expect(scene?["layout"]?.objectValue?["header"]?.stringValue == "AQI=")
        #expect(JSONValue.object(payload).pythonDumpsData().count < 100_000)
    }

    @Test func checkedRenderEndpointMustStillScaleToZeroAndHaveItsPinnedImage() async throws {
        let route = ServerlessRenderRoute.fl2va
        let endpoint = RunPodServerless.Endpoint(
            endpointID: "queue",
            templateID: "template",
            image: H3VideoVariant.renderImage
        )
        for minimum in [0, 1] {
            let config: JSONObject = [
                "image": .string(endpoint.image), "env": .object(route.environment),
                "timeout": .int(900_000), "workers": .object([
                    "min": .int(minimum),
                    "max": .int(1),
                    "idleTimeout": .int(5),
                ]),
                "gpu": .object(["count": .int(1), "pools": .array([.string("BLACKWELL_96")])]),
            ]
            let wire = RunPodWire(["GET api.runpod.io/v2/serverless/queue": (
                200,
                JSONValue.object(config).pythonDumps()
            )])
            let client = RunPodServerless(key: "key", transport: wire, render: route)
            if minimum == 0 {
                try await client.verifyRenderEndpoint(endpoint, route: route)
            } else {
                await #expect(throws: StudioError.self) {
                    try await client.verifyRenderEndpoint(endpoint, route: route)
                }
            }
        }
    }

    @Test func aRejectedRenderIsNotResubmittedOrTreatedAsAnUnknownJob() async {
        let wire = RunPodWire(["POST api.runpod.ai/v2/ep/run": (409, #"{"message":"paused"}"#)])
        let client = RunPodServerless(key: "key", transport: wire, render: .fl2va)
        await #expect(throws: RunPodServerless.SubmissionRejected.self) {
            try await client.submit([:], to: .init(endpointID: "ep", templateID: "tpl", image: image))
        }
        #expect(await wire.requests.count == 1)
    }

    @Test func excessiveServerlessRateStopsBeforeAdmission() async throws {
        let wire = RunPodWire([
            "GET api.runpod.io/v2/catalog/gpus": (
                200,
                #"{"gpus":[{"pool":"BLACKWELL_96","price":{"serverless":10}}]}"#
            ),
        ])
        let client = RunPodServerless(key: "key", transport: wire, render: .fl2va)
        await #expect(throws: StudioError.self) { try await client.renderRate() }
        #expect(await wire.requests.count == 1)
    }

    @Test func aFirstBuildCreatesALinkedTemplateAndAnEndpointWithTheCachedVAEs() async throws {
        let wire = RunPodWire([
            "POST api.runpod.io/v2/templates": (200, #"{"id": "tpl1"}"#),
            "POST api.runpod.io/graphql": (200, #"{"data": {"saveEndpoint": {"id": "ep1"}}}"#),
        ])
        let endpoint = try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(nil, image: image)
        #expect(endpoint == .init(endpointID: "ep1", templateID: "tpl1", image: image))
        let requests = await wire.requests
        #expect(requests.map(\.path) == ["api.runpod.io/v2/templates", "api.runpod.io/graphql"])
        let template = try #require(requests[0].body)
        #expect(template["image"] == .string(image) && template["serverless"] == .bool(true))
        let input = try #require(requests[1].body?["variables"]?.objectValue?["input"]?.objectValue)
        #expect(input["templateId"] == .string("tpl1"))
        #expect(input["workersMin"] == .int(0) && input["workersMax"] == .int(1))
        #expect(input["idleTimeout"] == .int(5) && input["executionTimeoutMs"] == .int(600_000))
        #expect(input["modelReferences"] ==
            .array(
                [.string(
                    "https://huggingface.co/RationallyPrime/MiniMax-H3-VAE:435c0e192d36bd689a311f55bfb9092197d4e7bb"
                )]
            ))
    }

    @Test func aNewWorkerImageUpdatesTheSavedTemplateInPlace() async throws {
        let saved = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: "old")
        let wire = RunPodWire([
            "GET api.runpod.io/v2/serverless/ep1": (200, #"{"id": "ep1"}"#),
            "PATCH api.runpod.io/v2/templates/tpl1": (200, #"{"id": "tpl1"}"#),
        ])
        let endpoint = try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(saved, image: image)
        #expect(endpoint == .init(endpointID: "ep1", templateID: "tpl1", image: image))
        let requests = await wire.requests
        #expect(requests.map(\.method) == ["GET", "PATCH"])
        #expect(requests[1].body?["image"] == .string(image))
    }

    @Test func anEndpointDeletedInTheConsoleIsReplacedAndItsTemplateRemoved() async throws {
        let saved = RunPodServerless.Endpoint(endpointID: "gone", templateID: "tplOld", image: image)
        let wire = RunPodWire([
            "GET api.runpod.io/v2/serverless/gone": (404, #"{"error": "not found"}"#),
            "DELETE api.runpod.io/v2/templates/tplOld": (204, ""),
            "POST api.runpod.io/v2/templates": (200, #"{"id": "tpl2"}"#),
            "POST api.runpod.io/graphql": (200, #"{"data": {"saveEndpoint": {"id": "ep2"}}}"#),
        ])
        let endpoint = try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(saved, image: image)
        #expect(endpoint == .init(endpointID: "ep2", templateID: "tpl2", image: image))
        let calls = await wire.requests.map { "\($0.method) \($0.path)" }
        #expect(calls.contains("DELETE api.runpod.io/v2/templates/tplOld"))
    }

    @Test func removingAnEndpointSucceedsWhileRunpodStillHoldsItsTemplate() async throws {
        let endpoint = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: image)
        let wire = RunPodWire([
            "DELETE api.runpod.io/v2/serverless/ep1": (204, ""),
            "DELETE api.runpod.io/v2/templates/tpl1":
                (400, #"{"detail": "Template is still held by deleted endpoint ep1, which is pending cleanup."}"#),
        ])
        try await RunPodServerless(key: "k", transport: wire).remove(endpoint)
        #expect(await wire.requests.map(\.method) == ["DELETE", "DELETE"])
    }

    @Test func aGraphQLRefusalNamesItsReasonAndLeavesNoTemplateBehind() async throws {
        let wire = RunPodWire([
            "POST api.runpod.io/v2/templates": (200, #"{"id": "tpl1"}"#),
            "POST api.runpod.io/graphql": (200, #"{"errors": [{"message": "max workers exceeded"}]}"#),
            "DELETE api.runpod.io/v2/templates/tpl1": (204, ""),
        ])
        let error = await #expect(throws: StudioError.self) {
            try await RunPodServerless(key: "k", transport: wire).ensureEndpoint(nil, image: image)
        }
        #expect(error?.localizedDescription.contains("max workers exceeded") == true)
        #expect(await wire.requests.last.map { "\($0.method) \($0.path)" } == "DELETE api.runpod.io/v2/templates/tpl1")
    }

    @Test func aRefusedJobReportsTheWorkersReason() async throws {
        let endpoint = RunPodServerless.Endpoint(endpointID: "ep1", templateID: "tpl1", image: image)
        let wire = RunPodWire([
            "GET api.runpod.ai/v2/ep1/status/job1":
                (200, #"{"status": "COMPLETED", "output": {"error": "The manifest lists no sources."}}"#),
        ])
        let job = try await RunPodServerless(key: "k", transport: wire).status(of: "job1", on: endpoint)
        #expect(job.state == .completed && job.error == "The manifest lists no sources.")
    }

    // MARK: Inputs and outputs

    private func manifest(_ names: [String]) -> ReferenceAssetManifest {
        ReferenceAssetManifest(
            slug: "violet", name: "VIOLET", role: .character, conceptType: "identity",
            referenceMegapixels: 0.7, videoFramePolicy: .padFinalFrame,
            sources: names.map { .init(filename: $0, kind: .image, originalName: $0) }
        )
    }

    @Test func theJobInputCarriesTheManifestAndEveryStagedFile() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let picture = folder.appendingPathComponent("violet.png")
        try Data("png".utf8).write(to: picture)
        let input = try GPUWorkspace.serverlessJobInput(
            files: [.init(source: picture, stagedName: "s0001.png", sampleID: "violet", isAudio: false)],
            manifest: manifest(["s0001.png"])
        )
        #expect(input["files"] == .object(["s0001.png": .string(Data("png".utf8).base64EncodedString())]))
        #expect(input["manifest"]?.objectValue?["slug"] == .string("violet"))
    }

    @Test func inputsPastTheRequestCapAreRefusedBeforeAnythingIsSent() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let clip = folder.appendingPathComponent("long.mp4")
        try Data(count: RunPodServerless.maxRequestBytes).write(to: clip)
        #expect(throws: StudioError.self) {
            try GPUWorkspace.serverlessJobInput(
                files: [.init(source: clip, stagedName: "s0001.mp4", sampleID: "long", isAudio: false)],
                manifest: manifest(["s0001.mp4"])
            )
        }
    }

    /// The worker's stream: each file deflated, in parts of `chunk` bytes, then the list of sizes and SHA-256
    /// digests of the files as written.
    private func workerStream(_ files: [String: Data], chunk: Int = 4, corrupt: String? = nil, drop: Int? = nil)
        throws -> [JSONValue] {
        var items: [JSONValue] = []
        for (path, original) in files.sorted(by: { $0.key < $1.key }) {
            let data = try (original as NSData).compressed(using: .zlib) as Data
            let count = max(1, (data.count + chunk - 1) / chunk)
            for index in 0 ..< count where !(path != "receipt.json" && index == drop) {
                let piece = data[(index * chunk) ..< min(data.count, (index + 1) * chunk)]
                items.append(.object([
                    "path": .string(path), "chunk": .int(index), "chunks": .int(count),
                    "data": .string(Data(piece).base64EncodedString()),
                ]))
            }
        }
        items.append(.object(["files": .array(files.sorted { $0.key < $1.key }.map { path, data in
            .object([
                "path": .string(path), "size": .int(data.count), "encoding": .string("deflate"),
                "sha256": .string(path == corrupt ? String(repeating: "0", count: 64) : sha256(data)),
            ])
        })]))
        return items
    }

    private func builtPack() throws -> [String: Data] {
        let artifact = Data("refpack".utf8)
        let receipt = ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefPack: 289, audioTokens: 0,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.Kind.refpackVisual, path: "refpack/violet.safetensors",
                format: "bexplains.refpack", target: "h3", entryCount: 1, entryKinds: [.image],
                tokens: 289, sizeBytes: artifact.count, sha256: sha256(artifact)
            )],
            createdAt: "2026-12-11T03:00:00Z"
        )
        return try ["receipt.json": JSONEncoder().encode(receipt), "refpack/violet.safetensors": artifact]
    }

    @Test func returnedFilesArePublishedAsOneBuildFolder() throws {
        let project = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        let built = try GPUWorkspace.decodedServerlessOutputs(workerStream(builtPack()))
        let outcome = try makeIsolatedWorkspace().publishServerlessReferenceBuild(
            built, runID: "refasset-1", slug: "violet", projectDirectory: project
        )
        #expect(outcome.receipt.artifacts.map(\.path) == ["refpack/violet.safetensors"])
        let pack = outcome.outputDirectory.appendingPathComponent("refpack/violet.safetensors")
        #expect(try Data(contentsOf: pack) == Data("refpack".utf8))
        let siblings = try FileManager.default.contentsOfDirectory(
            atPath: outcome.outputDirectory.deletingLastPathComponent().path
        )
        #expect(siblings == ["refasset-1"])
    }

    /// The worker deflates with Python's `zlib.compressobj(6, zlib.DEFLATED, -15)`; these bytes came from it.
    @Test func whatThePythonWorkerDeflatesInflatesHere() throws {
        let original = Data("refpack refpack refpack".utf8)
        let items: [JSONValue] = [
            .object([
                "path": .string("receipt.json"), "chunk": .int(0), "chunks": .int(1),
                "data": .string("K0pNK0hMzlYoQqUB"),
            ]),
            .object(["files": .array([.object([
                "path": .string("receipt.json"), "size": .int(original.count), "encoding": .string("deflate"),
                "sha256": .string(sha256(original)),
            ])])]),
        ]
        #expect(try GPUWorkspace.decodedServerlessOutputs(items).map(\.data) == [original])
    }

    @Test func aLostPartIsRefused() throws {
        #expect(throws: StudioError.self) {
            try GPUWorkspace.decodedServerlessOutputs(workerStream(builtPack(), drop: 1))
        }
    }

    @Test func aFileDamagedInTransitIsRefused() throws {
        #expect(throws: StudioError.self) {
            try GPUWorkspace.decodedServerlessOutputs(
                workerStream(builtPack(), corrupt: "refpack/violet.safetensors")
            )
        }
    }
}

extension ReferenceAssetTests {
    func verifyWorkerAssembly(_ entries: [SceneBundleEntryInput], bundleURL: URL) throws {
        let dir = bundleURL.deletingLastPathComponent()
        let frozen = try ReferenceAssetSafetensors.freezeBundle(
            entries: entries, bundleName: "parapet-scene", outputURL: dir.appendingPathComponent("mac")
        )
        try JSONEncoder().encode(frozen.layout).write(to: dir.appendingPathComponent("layout.json"))
        let scripts = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("pod/scripts")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = scripts
        process.arguments = ["python3", "-c", """
        import hashlib, json, sys
        from pathlib import Path
        from render_serverless import assemble
        root = Path(sys.argv[1])
        files = [Path(p) for p in sys.argv[2:]]
        assemble(json.loads((root / "layout.json").read_bytes()),
                 {hashlib.sha256(p.read_bytes()).hexdigest(): p for p in files}, root / "worker")
        """, dir.path] + entries.map(\.fileURL.path)
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        let expected = try Data(contentsOf: bundleURL)
        let actual = try Data(contentsOf: dir.appendingPathComponent("worker"))
        #expect(expected == actual)
    }
}

extension RunPodServerlessTests {
    @Test(arguments: ["fixture", "unknown", "lost", "dropped"])
    func serverlessBuildPreservesWaitingRequestUntilSubmission(_ device: String) async throws {
        let item: JSONValue = .object(["stats": .object(["gpu": .string(device)])])
        let wire = device == "dropped"
            ? ServerlessLifecycleWire(streams: [.fail(.networkConnectionLost)])
            : ServerlessLifecycleWire(
                streams: [.items(state: "COMPLETED", items: [item])],
                status: ("COMPLETED", nil, 36000)
            )
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let root = temporaryTestDirectory("serverless-receipt")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let image = root.appendingPathComponent("input.heic")
        try FileManager.default.copyItem(at: MediaFixtures.rotatedHEIC, to: image)
        let request = ReferenceAssetBuildRequest(
            slug: "coat", name: "Coat", trigger: nil, config: ConceptReferenceConfig(role: .outfit),
            visualInputs: [.init(sampleID: "coat", fileURL: image, kind: .image)], audioInput: nil
        )
        session.gpu.provider = RunPodProvider(key: "build-fixture", transport: wire)
        let jobs = session.compute.jobs
        var wakes = 0
        jobs.ready = { wakes += 1 }
        jobs.makeBookmark = { Data($0.path.utf8) }
        var proposed = ComputeJob(kind: .referenceBuild, origin: root)
        proposed.remoteID = "build"
        proposed.request = .reference(request)
        let queued = try jobs.enqueue(proposed, in: root)
        session.compute.presentRefPackEndpointNotice = { false }
        await #expect(throws: CancellationError.self) {
            _ = try await session.gpu.buildReferenceAsset(request, in: root, runID: "build") { _ in }
        }
        #expect(jobs.records == [queued])
        #expect(await wire.runRequests == 0)
        #expect(wakes == 0)
        session.compute.presentRefPackEndpointNotice = { true }
        if device == "lost" { await wire.loseNextReply() }
        // Even after execution, a stream missing its output listing cannot produce a usable pack.
        await #expect(throws: StudioError.self) {
            _ = try await session.gpu.buildReferenceAsset(request, in: root, runID: "build") { _ in }
        }
        #expect(await wire.runRequests == 1)
        let unresolved = device == "lost" || device == "dropped"
        #expect(wakes == (unresolved ? 0 : 1))
        #expect(jobs.records.count == 1)
        let row = try #require(jobs.records.first)
        #expect(row.state == (unresolved ? .unknown : .failed) && row.id == queued.id)
        try await verifyReopenedBuild(session, preferences, row, wire, request, root, device)
        if device == "dropped" {
            #expect(await wire.cancelRequests == 2)
            #expect(session.needsCloseConfirmation && row.cost == nil)
            #expect(row.detail.contains("did not confirm"))
        } else if device == "lost" {
            #expect(row.remoteID == nil && row.cost == nil)
            #expect(session.needsCloseConfirmation)
            #expect(row.detail.contains("may still be running"))
        } else {
            #expect(row.remoteID == "rp-reconnect-1")
            if device == "fixture" {
                let cost = try #require(row.cost)
                #expect(abs(cost - 0.0134) < 0.000001)
            } else {
                #expect(row.cost == nil)
            }
        }
    }

    @Test(arguments: [true, false])
    func missingRemoteJobOnlySettlesAfterSubmittedExpiry(stopping: Bool) async throws {
        let wire = ServerlessLifecycleWire(streams: [], status: ("MISSING", nil, nil))
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        let jobs = f.session.compute.jobs
        var row = try #require(jobs.records.first)
        for expired in [false, true] {
            row.serverlessExpiry = expired ? .distantPast : .distantFuture
            jobs.restore([row])
            if stopping {
                await f.session.stopEverything()
            } else {
                f.session.checkComputeJob(row)
                await f.session.task?.value
            }
            let take = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: row.id)
            #expect(f.session.hasStoppableCloudWork != expired)
            #expect((take.execution.state == .failed) == expired)
            #expect((jobs.records.first?.state == .failed) == expired)
            #expect(jobs.records.first?.stopRequested != true)
            if expired { #expect(take.execution.failure?.contains("expired") == true) }
        }
        #expect(await wire.runRequests == 0)
    }

    @Test func referenceBuildIncludesItsPolicyInTheWireSize() throws {
        let client = RunPodServerless(key: "k", transport: RunPodWire([:]))
        let body = try client.submission([:])
        #expect(body["policy"]?.objectValue?["executionTimeout"] == .int(600_000))
        #expect(body["policy"]?.objectValue?["ttl"] == .int(1_560_000))
        let data = String(repeating: "x", count: RunPodServerless.maxRequestBytes - 40)
        #expect(throws: StudioError.self) { try client.submission(["data": .string(data)]) }
    }
}
