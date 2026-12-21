import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import ShotsMedia
import Testing

private actor LTXWire: HTTPTransport {
    static let image = "fixture/ltx@sha256:" + String(repeating: "a", count: 64)
    let lifecycle = ServerlessLifecycleWire(streams: [.fail(.networkConnectionLost)])
    private var storedReadToken = false
    var gated = false
    var wrongRevision = false
    private(set) var body: Data?
    private(set) var posts = 0
    func denyAccess() {
        gated = true
    }

    func changeRevision() {
        wrongRevision = true
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        let route = ServerlessRenderRoute.ltx25
        func ok(_ value: JSONObject) -> HTTPResponse {
            HTTPResponse(status: 200, body: JSONValue.object(value).pythonDumpsData())
        }
        if request.httpMethod == "POST" { posts += 1 }
        if path.hasSuffix("/whoami-v2") {
            return ok(["auth": .object(["accessToken": .object(["role": .string("read")])])])
        }
        if request.httpMethod == "HEAD" {
            #expect(path.hasPrefix("/Lightricks/LTX-2.5/resolve/\(route.revision)/diffusion_models/"))
            return HTTPResponse(status: gated ? 403 : 200, body: Data())
        }
        if path.hasSuffix("/account/secrets") {
            if request.httpMethod == "GET" { return ok(["secrets": .array([])]) }
            let secret = try JSONValue(parsing: #require(request.httpBody)).objectValue
            storedReadToken = secret?["name"]?.stringValue == H3VideoVariant.secret
                && secret?["value"]?.stringValue == "fixture"
            return ok([:])
        }
        if path.hasSuffix("/catalog/gpus") {
            return ok(["gpus": .array([.object([
                "pool": .string("BLACKWELL_96"), "price": .object(["serverless": .double(2.5)]),
            ])])])
        }
        if path.hasSuffix("/serverless/fixture-endpoint") {
            var environment = route.environment
            if wrongRevision { environment["RENDER_REVISION"] = .string(String(repeating: "0", count: 40)) }
            return ok([
                "image": .string(Self.image), "env": .object(environment), "timeout": .int(900_000),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "gpu": .object(["count": .int(1), "pools": .array([.string("BLACKWELL_96")])]),
            ])
        }
        if let body = request.httpBody {
            let json = try JSONValue(parsing: body).objectValue
            if path.hasSuffix("/run") {
                self.body = body
            } else if path.hasSuffix("/templates") {
                #expect(json?["image"]?.stringValue == Self.image)
                #expect(storedReadToken)
                #expect(json?["env"]?.objectValue?["HF_TOKEN"]?.stringValue == PodSecrets
                    .reference(H3VideoVariant.secret))
                #expect(json?["env"]?.objectValue == route.environment)
            } else if path.hasSuffix("/graphql") {
                let input = json?["variables"]?.objectValue?["input"]?.objectValue
                #expect(input?["modelReferences"] == .array([.string(route.reference)]))
            }
        }
        return try await lifecycle.send(request)
    }
}

extension RunPodServerlessTests {
    /// Exercise the bytes sent to /run, including the worker's strict JSON number checks.
    nonisolated static func validateWithWorker(_ body: Data, in folder: URL) throws {
        let file = folder.appendingPathComponent("submission.json")
        try body.write(to: file)
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = ["python3", "-c", """
        import json, sys
        from pathlib import Path
        import ltx_serverless as worker
        worker.TEMPLATE = Path('../../app/Sources/ConceptStudio/Resources/Cockpit/ltx-clip.json')
        worker.validate(json.loads(Path(sys.argv[1]).read_bytes())['input'])
        """, file.path]
        try process.run()
        process.waitUntilExit()
        #expect(process.terminationStatus == 0)
    }

    private func openLTX(
        _ wire: LTXWire, _ root: URL, _ preferences: IsolatedDefaults, _ secrets: MemorySecretStore
    ) -> StudioSession {
        let session = StudioSession(
            preferences: preferences.defaults, secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { URL(fileURLWithPath: String(bytes: $0, encoding: .utf8) ?? "") }
        session.gpu.provider = RunPodProvider(key: "rpa_ltx_fixture", transport: wire)
        return session
    }

    @Test func incompatibleLTXMovieStaysAccessibleOutsideTheEdit() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Kitchen")
        let shot = try #require(scene.shots.first)
        let plan = ShotPlan(writtenShot: "A blue cube slides across the table. A single knock.")
        let take = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let clip = root.appendingPathComponent("wrong.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: clip)
        let bytes = try Data(contentsOf: clip)
        let output = try project.attemptFolder(take, sceneID: scene.id).appendingPathComponent("outputs")
        var pages = try ServerlessMovie(output: output)
        try pages.save(movieStream(bytes))
        await #expect(throws: StudioError.self) { try await pages.collect(take, in: project, output: output) }
        #expect(try Data(contentsOf: output.appendingPathComponent("unmatched-\(sha256(bytes)).mp4")) == bytes)
        #expect(!FileManager.default.fileExists(atPath: output.appendingPathComponent("take.mp4").path))
    }

    private func kitchenTake(
        in project: inout ProductionProject,
        draft: Bool
    ) async throws -> (PrevisScene, TakeRecord) {
        var scene = try project.createScene(named: "Kitchen")
        // The delivered test movie is 512 × 960. Drafts and full takes round to different grids.
        scene.shots[0].canvas = ShotCanvas(width: 512, height: 960)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let shot = try #require(scene.shots.first)
        var plan = ShotPlan(writtenShot: "In the kitchen she stops stirring. The clink stops with her.", fixedSeed: 42)
        plan.controls[ShotPlan.megapixels.fieldID] = .double(512.0 * 960 / 1_000_000)
        if draft { plan.ltxDraftOnly = true }
        let take = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        return (scene, take)
    }

    @Test(arguments: ["recover", "draft", "cancel", "lostID", "wrongRevision", "gated"])
    func ltxUsesItsOwnQueueAndNeverResubmits(_ scenario: String) async throws {
        let root = temporaryTestDirectory()
        let preferences = IsolatedDefaults()
        defer {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let wire = LTXWire()
        let secrets = MemorySecretStore()
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let (scene, take) = try await kitchenTake(in: &project, draft: scenario == "draft")
        let session = openLTX(wire, root, preferences, secrets)
        let api = wire.lifecycle
        if scenario == "lostID" { await api.loseNextReply() }
        if scenario == "gated" { await wire.denyAccess() }
        if scenario == "wrongRevision" { await wire.changeRevision() }
        await #expect(throws: (any Error).self) {
            try await session.submitHubRender(
                take, project: project, sceneID: scene.id, repositories: "", token: "fixture",
                hubTransport: wire, ltxImage: LTXWire.image
            )
        }
        if scenario == "wrongRevision" || scenario == "gated" {
            #expect(await api.runRequests == 0)
            #expect(session.compute.jobs.records.isEmpty)
            if scenario == "gated" { #expect(await wire.posts == 0) }
            return
        }
        #expect(await api.runRequests == 1)
        let sent = try #require(await wire.body)
        #expect(try JSONValue(parsing: sent).objectValue?["input"]?.objectValue == take.ltxPayload(in: root))
        if scenario == "recover" || scenario == "draft" { try Self.validateWithWorker(sent, in: root) }
        #expect((take.request.graph["upscale"] == nil) == (scenario == "draft"))
        let reopened = openLTX(wire, root, preferences, secrets)
        let row = try #require(reopened.compute.jobs.records.first)
        #expect(row.state == .unknown)
        #expect(reopened.gpu.renderEndpoint(.fl2va) == nil)
        #expect(reopened.gpu.renderEndpoint(.ref2va) == nil)
        #expect(reopened.gpu.renderEndpoint(.ltx25)?.endpointID == "fixture-endpoint")
        if scenario == "lostID" {
            #expect(row.remoteID == nil)
            reopened.checkComputeJob(row)
            await reopened.task?.value
            #expect(reopened.errorMessage?.contains("may be billing") == true)
        } else if scenario == "cancel" {
            await api.setStatus("CANCELLED", executionTime: 7200)
            await reopened.stopServerlessWork()
            #expect(await api.cancelRequests == 1)
            #expect(reopened.compute.jobs.records.first?.state == .failed)
        } else {
            let clip = root.appendingPathComponent("fixture.mp4")
            try ProductionMovieFixture.copy(frames: 121, to: clip)
            let data = try Data(contentsOf: clip)
            var items = movieStream(data)
            var receipt = try #require(items.removeLast().objectValue)
            receipt["warning"] = .string("Review sound.")
            items.append(.object(receipt))
            await api.enqueueStreams([.items(state: "COMPLETED", items: items)])
            await api.setStatus("COMPLETED", executionTime: 7200)
            reopened.checkComputeJob(row)
            await reopened.task?.value
            let restored = try ProductionProject.open(at: root)
            let saved = try restored.takes(sceneID: scene.id, shotID: take.shotID)
            let result = try #require(saved.first)
            #expect(saved.count == 1 && result.id == take.id)
            #expect(result.execution.warning == "Review sound.")
            #expect(result.execution.modelRevisions == take.execution.modelRevisions)
            #expect(result.request.renderModel == .ltx25 && result.cost.gpuCost == 0.005)
            #expect(result.completedMovie?.digest == sha256(data))
            #expect(result.completedMovie?.media?.audioTracks == 1)
        }
        #expect(await api.runRequests == 1)
    }
}

extension RunPodServerlessTests {
    @Test(arguments: ["first", "paired", "draft"])
    func ltxFrozenKeysReachTheWorkerInOrderAndSurviveReopening(mode: String) async throws {
        let paired = mode == "paired"
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        try project.saveDefaultRenderModel(.ltx25)
        let scene = try project.createScene(named: "Kitchen")
        let shot = try #require(scene.shots.first)
        var plan = ShotPlan(writtenShot: "She stops stirring as the spoon knocks against the cup.", fixedSeed: 42)
        if mode == "draft" { plan.ltxDraftOnly = true }
        for endpoint in ShotFrameEndpoint.allCases where endpoint == .first || paired {
            let context = try #require(CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            context.setFillColor(CGColor(gray: endpoint == .first ? 0.1 : 0.9, alpha: 1))
            context.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
            let url = root.appendingPathComponent(endpoint.rawValue + ".png")
            try MediaEditor.png(#require(context.makeImage())).write(to: url)
            try plan.setSource(project.importFramePicture(url), for: endpoint)
            try FileManager.default.removeItem(at: url)
        }
        let frozen = try await project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        let review = try LTXKeyReview(take: frozen, sceneID: scene.id, plan: plan, directory: root)
        #expect(review.images.count == (paired ? 2 : 1))
        var changed = plan
        changed.setSource(.none, for: .first)
        #expect(throws: StudioError.self) { try review.reviewedTake(shot: shot, scene: scene, plan: changed) }
        try project.saveTake(frozen, sceneID: scene.id)
        let opened = try ProductionProject.open(at: root)
        let take = try opened.take(sceneID: scene.id, shotID: shot.id, id: frozen.id)
        let client = RunPodServerless(key: "", transport: LTXWire(), render: .ltx25)
        let input = try take.ltxPayload(in: root)
        let submission = try client.submission(input)
        try Self.validateWithWorker(JSONValue.object(submission).pythonDumpsData(), in: root)
        let replay = try opened.replay(take)
        #expect(try replay.ltxPayload(in: root)["assets"] == input["assets"])
        #expect(replay.inputs.map(\.digest) == frozen.inputs.map(\.digest))
        if !paired {
            var tampered = take
            tampered.request.ltxSingleStageDraft = mode != "draft"
            #expect(throws: StudioError.self) { try tampered.ltxPayload(in: root) }
        }
        if paired {
            var wide = take
            let canvas = ShotCanvas(width: 6208, height: 2592)
            wide.request.graph = try LTXClip.graph(
                id: take.id, prompt: take.request.reviewedPrompt, seed: take.request.seed,
                frames: take.request.expectedFrameCount, canvas: canvas, inputs: take.inputs
            )
            #expect(ShotFrame.resolution(for: wide.request) == canvas)
            let submission = try client.submission(wide.ltxPayload(in: root))
            try Self.validateWithWorker(JSONValue.object(submission).pythonDumpsData(), in: root)
            var swapped = take
            swapped.inputs.reverse()
            #expect(throws: StudioError.self) { try swapped.ltxPayload(in: root) }
        }
        var huge = input
        huge["padding"] = .string(String(repeating: "a", count: RunPodServerless.maxRequestBytes))
        #expect(throws: StudioError.self) { try client.submission(huge) }
        let path = try #require(take.inputs.first?.retainedPath)
        try Data("changed".utf8).write(to: root.appendingPathComponent(path))
        #expect(throws: StudioError.self) { try take.ltxPayload(in: root) }
    }
}
