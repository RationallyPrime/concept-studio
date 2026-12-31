import AppKit
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

/// Deterministic RunPod + Hugging Face wire for isolated `.h3Image` serverless still tests.
actor H3StillServerlessWire: HTTPTransport {
    struct StreamPage: Sendable {
        let state: String
        let items: [JSONValue]
    }

    private(set) var runBodies: [JSONObject] = []
    private(set) var cancelPaths: [String] = []
    private(set) var statusPaths: [String] = []
    private(set) var headPaths: [String] = []
    private var streamPages: [StreamPage] = []
    private var statusReply: (state: String, executionTime: Int?, delayTime: Int?) = ("COMPLETED", 12000, 1500)
    private var runCounter = 0
    private var blobFiles: [String: (path: String, bytes: Int, sha256: String)] = [:]
    private var failNextStream = false

    func registerHubBlob(path: String, data: Data, sha256: String) {
        blobFiles[sha256] = (path, data.count, sha256)
    }

    func setStreamPages(_ pages: [StreamPage]) {
        streamPages = pages
    }

    func setStatus(_ state: String, executionTime: Int? = nil, delayTime: Int? = nil) {
        statusReply = (state, executionTime, delayTime)
    }

    func setFailNextStream(_ fail: Bool) {
        failNextStream = fail
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""
        if host == "huggingface.co" {
            return handleHuggingFace(method: method, path: path)
        }
        if let control = try handleRunPodControl(method: method, path: path) {
            return control
        }
        return try handleRunPodQueue(method: method, path: path, body: request.httpBody)
    }

    private func handleHuggingFace(method: String, path: String) -> HTTPResponse {
        if method == "GET", path == "/api/whoami-v2" {
            return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
        }
        if method == "HEAD" {
            headPaths.append(path)
            return HTTPResponse(status: 200, body: Data())
        }
        if method == "GET", path.hasPrefix("/api/datasets/") || path.hasPrefix("/api/models/") {
            let siblings: [JSONValue] = blobFiles.values.map { blob in
                .object([
                    "rfilename": .string(blob.path),
                    "size": .int(blob.bytes),
                    "lfs": .object(["sha256": .string(blob.sha256)]),
                ])
            }
            let body: JSONValue = .object([
                "private": .bool(true),
                "sha": .string(ServerlessRenderRoute.h3Image.revision),
                "siblings": .array(siblings),
            ])
            return HTTPResponse(status: 200, body: body.pythonDumpsData())
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }

    private func handleRunPodControl(method: String, path: String) throws -> HTTPResponse? {
        if path.hasSuffix("/catalog/gpus") {
            let body = #"{"gpus":[{"id":"pro6000","pool":"BLACKWELL_96","price":{"serverless":3.5}}]}"#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        if method == "GET", path.hasSuffix("/serverless/ep-h3-image") {
            let route = ServerlessRenderRoute.h3Image
            let config: JSONValue = try .object([
                "image": .string(route.image()),
                "env": .object(route.environment(readsHub: true)),
                "timeout": .int(Int(route.timeout * 1000)),
                "gpu": .object(["count": .int(1), "pools": .array([.string(route.pool)])]),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
            ])
            return HTTPResponse(status: 200, body: config.pythonDumpsData())
        }
        if method == "POST", path.hasSuffix("/templates") {
            return HTTPResponse(status: 200, body: Data(#"{"id":"tpl-h3-image"}"#.utf8))
        }
        if method == "POST", path.hasSuffix("/graphql") {
            let body = #"{"data":{"saveEndpoint":{"id":"ep-h3-image"},"myself":{"id":"u1"}}}"#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        if method == "GET", path.hasSuffix("/secrets") {
            return HTTPResponse(status: 200, body: Data(#"{"secrets":[]}"#.utf8))
        }
        if method == "POST", path.hasSuffix("/secrets") {
            return HTTPResponse(status: 200, body: Data(#"{"id":"sec-1"}"#.utf8))
        }
        return nil
    }

    private func handleRunPodQueue(method: String, path: String, body: Data?) throws -> HTTPResponse {
        if method == "POST", path.hasSuffix("/run") {
            if let body, let parsed = try JSONValue(parsing: body).objectValue {
                runBodies.append(parsed)
            }
            runCounter += 1
            return HTTPResponse(status: 200, body: Data(#"{"id":"still-job-\#(runCounter)"}"#.utf8))
        }
        if method == "POST", path.contains("/cancel/") {
            cancelPaths.append(path)
            return HTTPResponse(status: 200, body: Data(#"{"status":"CANCELLED"}"#.utf8))
        }
        if method == "GET", path.contains("/stream/") {
            if failNextStream {
                failNextStream = false
                throw URLError(.networkConnectionLost)
            }
            let page = streamPages.isEmpty ? StreamPage(state: "COMPLETED", items: []) : streamPages.removeFirst()
            let payload: JSONValue = .object([
                "status": .string(page.state),
                "stream": .array(page.items.map { .object(["output": $0]) }),
            ])
            return HTTPResponse(status: 200, body: payload.pythonDumpsData())
        }
        if method == "GET", path.contains("/status/") {
            statusPaths.append(path)
            var payload: JSONObject = ["status": .string(statusReply.state)]
            if let exec = statusReply.executionTime { payload["executionTime"] = .int(exec) }
            if let delay = statusReply.delayTime { payload["delayTime"] = .int(delay) }
            return HTTPResponse(status: 200, body: JSONValue.object(payload).pythonDumpsData())
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }
}

@MainActor
@Suite("H3 Image serverless stills", .serialized)
struct H3StillServerlessTests {
    private func prohibitActivation() {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private func makePNG(width: Int = 64, height: Int = 64, red: UInt8) throws -> Data {
        let context = try #require(CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(red: CGFloat(red) / 255, green: 0.2, blue: 0.4, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return try MediaEditor.png(#require(context.makeImage()))
    }

    private func makeStillStream(
        batchID: UUID,
        pngs: [Data],
        chunkSize: Int = 256
    ) -> [H3StillServerlessWire.StreamPage] {
        var items: [JSONValue] = [.object(["phase": .string("staging")]), .object(["phase": .string("rendering")])]
        var manifest: [JSONValue] = []
        for (idx, png) in pngs.enumerated() {
            let name = String(format: "still-%@_%05d_.png", batchID.uuidString, idx + 1)
            let chunks = max(1, (png.count + chunkSize - 1) / chunkSize)
            for chunkIndex in 0 ..< chunks {
                let start = chunkIndex * chunkSize
                let end = min(png.count, start + chunkSize)
                let slice = png[start ..< end]
                items.append(.object([
                    "path": .string(name),
                    "chunk": .int(chunkIndex),
                    "chunks": .int(chunks),
                    "data": .string(slice.base64EncodedString()),
                ]))
            }
            let digest = SHA256.hash(data: png).map { String(format: "%02x", $0) }.joined()
            manifest.append(.object([
                "path": .string(name),
                "size": .int(png.count),
                "sha256": .string(digest),
            ]))
        }
        items.append(.object(["files": .array(manifest)]))
        items.append(.object([
            "stats": .object(["stage_s": .double(0.4), "render_s": .double(9.2), "stream_s": .double(0.3)]),
        ]))
        return [
            .init(state: "IN_PROGRESS", items: Array(items.prefix(2))),
            .init(state: "COMPLETED", items: Array(items.dropFirst(2))),
            .init(state: "COMPLETED", items: []),
        ]
    }

    private func makeFixture(
        wire: H3StillServerlessWire,
        withTrainingPod: Bool = false
    ) async throws -> (session: StudioSession, project: ProductionProject, cleanup: () -> Void) {
        let root = temporaryTestDirectory("h3-still-serverless")
        let prefs = IsolatedDefaults()
        let secrets = MemorySecretStore(["runpod": "rpa_still_key"])
        let session = StudioSession(
            preferences: prefs.defaults,
            secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        if withTrainingPod {
            _ = try await connectComputePod(to: session)
            session.gpu.trainingState = "running"
        }
        session.gpu.provider = RunPodProvider(key: "rpa_still_key", transport: wire)
        session.gpuKeysLoadedFor = session.gpu
        let endpoint = try RunPodServerless.Endpoint(
            endpointID: "ep-h3-image", templateID: "tpl-h3-image", image: ServerlessRenderRoute.h3Image.image()
        )
        try session.gpu.preferences.set(
            JSONEncoder().encode(endpoint),
            forKey: session.gpu.renderEndpointKey(.h3Image)
        )
        var project = try ProductionProject.create(at: root)
        _ = try project.createScene(named: "Rooftop")
        session.production = project
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = {
            guard let path = String(data: $0, encoding: .utf8) else { throw CancellationError() }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let cleanup = {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        return (session, project, cleanup)
    }

    @Test func stillsUseScreenedWorkerAndExistingEncoderSnapshot() throws {
        let route = ServerlessRenderRoute.h3Image
        let env = route.environment(readsHub: true)
        #expect(try route.image().hasSuffix("@sha256:40b8a3b7348a92f27a979be7ca7850ad514d6fa8c7467cedde560635242546a9"))
        #expect(route.reference == ServerlessRenderRoute.h3Encoder.reference)
        #expect(env["STILL_MODEL_REPO"] == .string(route.repo))
        #expect(env["RENDER_REVISION"] == .string(route.revision))
        #expect(env["RENDER_INVENTORY_SHA256"] == .string(
            "e34c04a4a6224695036488f0db3278f76ddc2d5b0537c39852803a9a5fd74f28"
        ))
        #expect(env["RENDER_TIMEOUT_SECONDS"] == .string("520"))
    }

    @Test func rejectsArbitraryGraphsAndAcceptsApprovedTextEditAndRefPackSubmissions() throws {
        let client = RunPodServerless(
            key: "rpa_still_key", transport: H3StillServerlessWire(),
            render: .h3Image
        )
        let id = UUID()
        let prefix = "still-\(id.uuidString)"
        let validGraph = try H3ImageGraph.make(
            prompt: "Rainy neon balcony.", width: 768, height: 1344, seeds: [42], source: .text, prefix: prefix
        )
        _ = try client.submission(["graph": .object(validGraph), "assets": .object([:])])

        // Reject injected node.
        var tampered = validGraph
        tampered["extra"] = .object(["class_type": .string("SaveImage"), "inputs": .object([:])])
        #expect(throws: RunPodServerless.SubmissionRejected.self) {
            _ = try client.submission(["graph": .object(tampered), "assets": .object([:])])
        }

        // Reject unexpected asset on text-only graph.
        #expect(throws: RunPodServerless.SubmissionRejected.self) {
            _ = try client.submission([
                "graph": .object(validGraph),
                "assets": .object(["a.png": .object(["sha256": .string(String(repeating: "a", count: 64))])]),
            ])
        }
    }

    @Test func fourStillsCompiledRefPackAndOneStillEditRunBesideTrainingPod() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire, withTrainingPod: true)
        defer { f.cleanup() }
        var project = f.project
        var asset = project.newAsset(name: "Nora", role: .character)
        asset.description = "Short dark hair and burgundy turtleneck."
        try project.storeAsset(asset)
        _ = try writeTestRefPackBuild(
            in: project.directory, slug: asset.slug, name: asset.name, role: .character,
            buildID: "one", imageCount: 2, includeAudio: true, seedByte: 5
        )
        // Publish visual build to Hub (audio stays out of stills).
        let record = try #require(project.refPackBuilds(slug: asset.slug).first)
        let visual = try #require(record.artifact(for: .refpackVisual))
        let visualURL = record.buildDirectory.appendingPathComponent(visual.path)
        let visualData = try Data(contentsOf: visualURL)
        await wire.registerHubBlob(
            path: "nora/visual.safetensors",
            data: visualData,
            sha256: visual.sha256.lowercased()
        )

        let draft = StillDraft(
            prompt: "Standing beside a rain-wet window.", width: 64, height: 64,
            routes: [ShotRoute(slug: asset.slug, buildID: "one")], count: 4
        )
        let batch = try draft.freeze(in: project, quote: nil, serverless: true)
        let fourPNGs = try (0 ..< 4).map { try makePNG(red: UInt8(50 * ($0 + 1))) }
        await wire.setStreamPages(makeStillStream(batchID: batch.id, pngs: fourPNGs))

        #expect(f.session.gpu.isTraining && f.session.gpu.appWorkInFlight == 0)
        try await f.session.submitServerlessStills(
            batch, in: project, repositories: "datasets/filmmaker/packs", token: "hf_read_test",
            hubTransport: wire
        )
        #expect(f.session.gpu.isTraining && f.session.gpu.appWorkInFlight == 0)

        let savedBatch = try project.stillBatch(batch.id)
        #expect(savedBatch.pictures.count == 4)
        #expect(savedBatch.isServerless && savedBatch.promptID == "still-job-1")
        #expect((savedBatch.gpuCost ?? 0) > 0)
        #expect(savedBatch.workerTiming?.render == 9.2)
        for (idx, pic) in savedBatch.pictures.enumerated() {
            #expect(try Data(contentsOf: pic.file(in: project)) == fourPNGs[idx])
        }
        let firstBody = try #require(await wire.runBodies.first)
        let firstAssets = try #require(firstBody["input"]?.objectValue?["assets"]?.objectValue)
        let bundleKey = try #require(firstAssets.pairs.first?.key)
        #expect(bundleKey.hasPrefix("conceptstudio/") && bundleKey.hasSuffix(".references.safetensors"))
        #expect(firstAssets[bundleKey]?.objectValue?["layout"] != nil)

        // Now edit picture #3 (single still, inline PNG).
        let targetPic = savedBatch.pictures[2]
        let editDraft = StillDraft(
            prompt: "Turn on a warm desk lamp.",
            width: 64,
            height: 64,
            original: targetPic,
            count: 1
        )
        let editBatch = try editDraft.freeze(in: project, quote: nil, serverless: true)
        let editedPNG = try makePNG(red: 240)
        await wire.setStreamPages(makeStillStream(batchID: editBatch.id, pngs: [editedPNG]))
        try await f.session.submitServerlessStills(
            editBatch, in: project, token: "hf_read_test", hubTransport: wire
        )
        let savedEdit = try project.stillBatch(editBatch.id)
        #expect(savedEdit.pictures.count == 1 && savedEdit.parent == targetPic)
        #expect(try Data(contentsOf: savedEdit.pictures[0].file(in: project)) == editedPNG)
        #expect(try project.stillGallery().count == 2)
    }

    @Test func outputCustodyRecoveryDuringBusyTrainingAndNoDuplicatePayment() async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire, withTrainingPod: true)
        defer { f.cleanup() }
        let project = f.project

        // 1. Corrupt/wrong-size PNG fails custody with ZERO partial files written and no retry.
        let badBatch = try StillDraft(prompt: "Window.", width: 64, height: 64, count: 1)
            .freeze(in: project, quote: nil, serverless: true)
        let wrongSizePNG = try makePNG(width: 96, height: 64, red: 120)
        await wire.setStreamPages(makeStillStream(batchID: badBatch.id, pngs: [wrongSizePNG]))
        await #expect(throws: StudioError.self) {
            try await f.session.submitServerlessStills(
                badBatch, in: project, token: "hf_read_test", hubTransport: wire
            )
        }
        #expect(try project.stillBatch(badBatch.id).pictures.isEmpty)
        let badOutput = try project.stillFolder(badBatch.id).appendingPathComponent("0.png")
        #expect(!FileManager.default.fileExists(atPath: badOutput.path))
        #expect(await wire.runBodies.count == 1)

        // 2. Network drop on stream leaves batch `.retained` (remote completed), blocks duplicate submit,
        // and automatic collection recovers it while training pod is busy (`gpu.isBusy == true`) with zero new /run.
        let batch = try StillDraft(prompt: "Skyline at dusk.", width: 64, height: 64, count: 1)
            .freeze(in: project, quote: nil, serverless: true)
        let goodPNG = try makePNG(red: 180)
        await wire.setFailNextStream(true)
        await wire.setStatus("COMPLETED", executionTime: 8000, delayTime: 500)
        await #expect(throws: URLError.self) {
            try await f.session.submitServerlessStills(
                batch, in: project, token: "hf_read_test", hubTransport: wire
            )
        }
        #expect(f.session.compute.jobs.hasUncollectedRetainedStills(in: project.directory))
        #expect(throws: StudioError.self) {
            _ = try f.session.requireServerlessComputeReady()
        }
        // Re-seed stream pages and collect automatically while training pod is busy!
        await wire.setStreamPages(makeStillStream(batchID: batch.id, pngs: [goodPNG]))
        f.session.gpu.isBusy = true
        await f.session.collectFinishedServerlessRenders()
        let recovered = try project.stillBatch(batch.id)
        #expect(recovered.pictures.count == 1)
        #expect(try Data(contentsOf: recovered.pictures[0].file(in: project)) == goodPNG)
        #expect(!f.session.compute.jobs.hasUncollectedRetainedStills(in: project.directory))
        #expect(await wire.runBodies.count == 2)

        // 3. Ambiguous `.unknown` still batch without remoteID never repeats before expiry.
        var ambiguous = try StillDraft(prompt: "Fog.", width: 64, height: 64, count: 1)
            .freeze(in: project, quote: nil, serverless: true)
        let endpoint = try RunPodServerless.Endpoint(
            endpointID: "ep-h3-image", templateID: "tpl-h3-image", image: ServerlessRenderRoute.h3Image.image()
        )
        ambiguous.renderEndpoint = endpoint
        ambiguous.server = endpoint.queueURL
        ambiguous.state = .unknown
        ambiguous.submittedAt = Date()
        try project.saveStills(ambiguous)
        var row = ComputeJob(id: ambiguous.id, kind: .render, origin: project.directory, state: .unknown)
        row.bookmark = Data(project.directory.path.utf8)
        row.request = .stills
        row.externalEndpoint = endpoint.queueURL
        row.serverlessExpiry = .distantFuture
        f.session.compute.jobs.restore([row])
        await f.session.collectFinishedServerlessRenders()
        #expect(f.session.compute.jobs.records.first { $0.id == ambiguous.id }?.state == .unknown)
        #expect(await wire.runBodies.count == 2)
    }

    @Test(arguments: [false, true])
    func retainedPicturesProtectTheQueueUntilCollectAfterExpiry(_ complete: Bool) async throws {
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire)
        defer { f.cleanup() }
        let project = f.project
        let draft = StillDraft(prompt: "Dawn.", width: 64, height: 64, count: 1)
        let batch = try draft.freeze(in: project, quote: nil, serverless: true)
        await wire.setFailNextStream(true)
        await #expect(throws: URLError.self) {
            try await f.session.submitServerlessStills(
                batch, in: project, token: "hf_read_test", hubTransport: wire
            )
        }
        let jobs = f.session.compute.jobs
        let endpoint = try #require(f.session.gpu.renderEndpoint(.h3Image))
        var retained = try #require(jobs.records.first { $0.id == batch.id })
        #expect(retained.state == .retained)
        #expect(!jobs.canRemoveRenderEndpoint(endpoint))
        let folder = try project.stillFolder(batch.id)
        var pages = try ServerlessMovie(output: folder)
        let stream = try makeStillStream(batchID: batch.id, pngs: [makePNG(red: 36)])
        try pages.save(stream[0].items + stream[1].items.prefix(1))

        // An older build let the queue disappear before the manifest arrived.
        f.session.gpu.preferences.removeObject(forKey: f.session.gpu.renderEndpointKey(.h3Image))
        await #expect(throws: StudioError.self) {
            try await f.session.recoverStills(retained, in: project)
        }
        #expect(jobs.hasUncollectedRetainedStills(in: project.directory))

        if complete { try pages.save(Array(stream[1].items.dropFirst())) }
        retained.finishedAt = .distantPast
        retained.serverlessExpiry = .distantPast
        jobs.restore([retained])
        try jobs.update(batch.id, state: .retained)
        #expect(!jobs.canRemoveRenderEndpoint(endpoint))
        try await f.session.recoverStills(retained, in: project)
        let saved = try project.stillBatch(batch.id)
        #expect(saved.state == (complete ? .done : .failed))
        #expect(saved.pictures.count == (complete ? 1 : 0))
        if !complete { #expect(saved.failure?.contains("expired") == true) }
        #expect(!jobs.hasUncollectedRetainedStills(in: project.directory))
        #expect(jobs.canRemoveRenderEndpoint(endpoint))
        #expect(await wire.runBodies.count == 1)
    }

    @Test func stillSheetServerlessUserFlowWorksOffscreenWithoutRenderPod() async throws {
        prohibitActivation()
        let wire = H3StillServerlessWire()
        let f = try await makeFixture(wire: wire, withTrainingPod: true)
        defer { f.cleanup() }
        try f.session.secrets.save("hf_read_test", account: f.session.gpu.renderTokenKey)

        var submittedBatches: [StillBatch] = []
        let sheet = StillSheet(
            session: f.session,
            project: f.project,
            submitServerless: { batch, token, publication in
                let pngs = try batch.seeds.indices.map { try makePNG(
                    width: batch.width,
                    height: batch.height,
                    red: UInt8(30 + $0 * 40)
                ) }
                await wire.setStreamPages(makeStillStream(batchID: batch.id, pngs: pngs))
                try await f.session.submitServerlessStills(
                    batch, in: f.project, token: token,
                    hubTransport: wire, publication: publication
                )
                submittedBatches.append(batch)
            },
            hubTransport: wire
        )
        let controls = ShotControls(content: sheet)
        defer { controls.close() }
        try await controls
            .requireText("Runs on RunPod Serverless and leaves any training pod alone. Video is a separate render.")
        f.session.stillDraft.width = 64
        f.session.stillDraft.height = 64
        try await controls.write("Quiet brick alley after rain.", in: "Picture direction")
        try await controls.press("Review inputs and price…")
        await f.session.editTask?.value
        try await controls.requireText("Review serverless H3 Image")
        try #require(await eventually { controls.isEnabled("Make four pictures") })
        try await controls.press("Make four pictures")
        await f.session.task?.value
        #expect(submittedBatches.count == 1)
        #expect(try f.project.stillGallery().first?.pictures.count == 4)
        #expect(f.session.gpu.isTraining && f.session.gpu.appWorkInFlight == 0)
    }

    @Test func exportSyntheticRealJobJSONWhenEnvSet() throws {
        let root = temporaryTestDirectory("h3-still-export")
        defer { try? FileManager.default.removeItem(at: root) }
        let project = try ProductionProject.create(at: root)
        var batch = try StillBatch(
            id: #require(UUID(uuidString: "11111111-2222-4333-8444-555555555555")),
            created: Date(timeIntervalSince1970: 1_766_900_000),
            prompt: "A minimalist studio still life of a ceramic coffee cup "
                + "on a pale oak table in soft morning window light.",
            width: 768,
            height: 1344,
            seeds: [42],
            routes: [],
            input: nil,
            parent: nil,
            quote: nil
        )
        let payload = try batch.prepareHubStills(files: [:], directory: project.directory)
        let client = RunPodServerless(
            key: "rpa_export_only",
            transport: H3StillServerlessWire(),
            render: .h3Image
        )
        let body = try client.submission(payload)
        let data = JSONValue.object(body).pythonDumpsData()
        let decoded = try JSONValue(parsing: data).objectValue
        #expect(decoded?["input"]?.objectValue?["graph"]?.objectValue?[H3ImageGraph.outputNode] != nil)
        #expect(decoded?["input"]?.objectValue?["assets"]?.objectValue?.pairs.isEmpty == true)
        #expect(decoded?["policy"]?.objectValue?["executionTimeout"] == .int(600_000))

        if let rawPath = ProcessInfo.processInfo.environment["CONCEPT_STUDIO_EXPORT_STILL_JOB_PATH"]?
            .trimmingCharacters(in: .whitespacesAndNewlines), !rawPath.isEmpty {
            let destination = URL(fileURLWithPath: rawPath)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let created = FileManager.default.createFile(
                atPath: destination.path, contents: data, attributes: [.posixPermissions: 0o600]
            )
            #expect(created)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: destination.path)
            let attrs = try FileManager.default.attributesOfItem(atPath: destination.path)
            let mode = (attrs[.posixPermissions] as? NSNumber)?.intValue
            #expect(mode == 0o600)
        }
    }
}
