import ConceptCore
@testable import ConceptStudio
import Foundation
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
            slug: "violet", name: "VIOLET", role: .character, conceptType: "identity", formats: ["refpack"],
            referenceMegapixels: 0.7, videoFramePolicy: .padFinalFrame,
            sources: names.map { .init(filename: $0, kind: .image, maskFilename: nil, originalName: $0) }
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
        let receipt = ConceptStudio.ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefpack: 289, visualTokensRefmod: 0, audioTokens: 0,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/violet.safetensors",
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
        let outcome = try GPUWorkspace(demoMode: true).publishServerlessReferenceBuild(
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
