import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

/// Multi-endpoint RunPod wire that records which endpoint each status/cancel/run request hit.
actor MultiEndpointServerlessWire: HTTPTransport {
    private(set) var runPaths: [String] = []
    private(set) var statusPaths: [String] = []
    private(set) var cancelPaths: [String] = []
    private var statusByEndpoint: [String: (state: String, executionTime: Int?)] = [:]
    private var holdStreams = false
    private var streamEntered: AsyncStream<Void>.Continuation?

    func setStatus(_ state: String, executionTime: Int? = nil, forEndpoint endpointID: String) {
        statusByEndpoint[endpointID] = (state, executionTime)
    }

    func holdStream(notifying continuation: AsyncStream<Void>.Continuation) {
        holdStreams = true
        streamEntered = continuation
    }

    private var runCounter = 0

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let host = request.url?.host ?? ""
        let path = request.url?.path ?? ""
        if host == "huggingface.co" { return handleHuggingFace(method: method, path: path) }
        if let response = handleRunPodControl(method: method, path: path) { return response }
        return try await handleRunPodQueue(method: method, path: path)
    }

    private func handleHuggingFace(method: String, path: String) -> HTTPResponse {
        if method == "GET", path.hasSuffix("/xet-write-token/main") {
            return HTTPResponse(
                status: 200,
                headers: [
                    "x-xet-cas-url": "https://cas-server.xethub.hf.co",
                    "x-xet-access-token": "xet-ticket-1",
                    "x-xet-token-expiration": "\(Int(Date().timeIntervalSince1970) + 3600)",
                ],
                body: Data("{}".utf8)
            )
        }
        if method == "GET", path.contains("/revision/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"sha":"0123456789abcdef0123456789abcdef01234567"}"#.utf8)
            )
        }
        if method == "POST", path.contains("/paths-info/") {
            return HTTPResponse(status: 200, body: Data("[]".utf8))
        }
        if method == "GET", path.hasPrefix("/api/datasets/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"private":true,"sha":"0123456789abcdef0123456789abcdef01234567"}"#.utf8)
            )
        }
        if method == "HEAD" { return HTTPResponse(status: 404, body: Data()) }
        if method == "POST", path.contains("/preupload/") {
            return HTTPResponse(
                status: 200,
                body: Data(#"{"files":[{"path":"c.bin","uploadMode":"lfs","shouldIgnore":false}]}"#.utf8)
            )
        }
        if method == "POST", path.contains("/info/lfs/objects/batch") {
            let body = #"{"objects":[{"oid":"abc","size":1,"actions":{"upload":"#
                + #"{"href":"https://example.invalid/upload"}}}]}"#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }

    private func handleRunPodControl(method: String, path: String) -> HTTPResponse? {
        if path.hasSuffix("/catalog/gpus") {
            let body = #"""
            {"gpus":[
                {"id":"rtx4090","pool":"ADA_24","price":{"serverless":1.34}},
                {"id":"rtx5090","pool":"ADA_32_PRO","price":{"serverless":1.89}}
            ]}
            """#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        if method == "POST", path.hasSuffix("/graphql") {
            func row(_ id: String, _ templateID: String, _ route: ServerlessRenderRoute) -> JSONValue {
                let image = (try? route.image()) ?? "img-\(id)"
                return .object([
                    "id": .string(id), "name": .string(route.name), "templateId": .string(templateID),
                    "modelReferences": .array([.string(route.reference)]),
                    "template": .object([
                        "id": .string(templateID), "isPublic": .bool(false), "imageName": .string(image),
                    ]),
                ])
            }
            let endpoints = [row("ep-h3-encoder", "tpl-enc", .h3Encoder), row("ep-h3-renderer", "tpl-ren", .h3Renderer)]
            let body: JSONValue = .object(["data": .object(["myself": .object(["endpoints": .array(endpoints)])])])
            return HTTPResponse(status: 200, body: body.pythonDumpsData())
        }
        if method == "GET", path.hasSuffix("/serverless/ep-h3-encoder")
            || path.hasSuffix("/serverless/ep-h3-renderer") {
            let route: ServerlessRenderRoute = path.hasSuffix("ep-h3-encoder") ? .h3Encoder : .h3Renderer
            let img = (try? route.image()) ?? "img"
            let config: JSONValue = .object([
                "image": .string(img),
                "env": .object(route.environment),
                "timeout": .int(Int(route.timeout * 1000)),
                "gpu": .object(["count": .int(1), "pools": .array([.string(route.pool)])]),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "dataCenterIds": .array(NativeH3Shot.locations.map(JSONValue.string)),
            ])
            return HTTPResponse(status: 200, body: config.pythonDumpsData())
        }
        return nil
    }

    private func handleRunPodQueue(method: String, path: String) async throws -> HTTPResponse {
        if method == "POST", path.hasSuffix("/run") {
            runPaths.append(path)
            runCounter += 1
            return HTTPResponse(status: 200, body: Data(#"{"id":"rp-run-\#(runCounter)"}"#.utf8))
        }
        if method == "POST", path.contains("/cancel/") {
            cancelPaths.append(path)
            return HTTPResponse(status: 200, body: Data(#"{"status":"CANCELLED"}"#.utf8))
        }
        if method == "GET", path.contains("/stream/") {
            if holdStreams {
                let held = AsyncStream<Void>.makeStream()
                streamEntered?.yield(())
                var events = held.stream.makeAsyncIterator()
                _ = await events.next()
                try Task.checkCancellation()
            }
            return HTTPResponse(status: 200, body: Data(#"{"status":"IN_PROGRESS","stream":[]}"#.utf8))
        }
        if method == "GET", path.contains("/status/") {
            statusPaths.append(path)
            let parts = path.split(separator: "/").map(String.init)
            let endpointID = parts.count >= 3 ? parts[1] : ""
            let reply = statusByEndpoint[endpointID] ?? ("IN_PROGRESS", nil)
            var payload: JSONObject = ["status": .string(reply.state)]
            if let executionTime = reply.executionTime { payload["executionTime"] = .int(executionTime) }
            return HTTPResponse(status: 200, body: JSONValue.object(payload).pythonDumpsData())
        }
        return HTTPResponse(status: 200, body: Data("{}".utf8))
    }
}

@MainActor
@Suite("Serverless recovery and concurrency", .serialized)
struct ServerlessRecoveryAndConcurrencyTests {
    private func prohibitActivation() {
        NSApplication.shared.setActivationPolicy(.prohibited)
    }

    private struct NativeH3TestFixture {
        let session: StudioSession
        let project: ProductionProject
        let sceneID: String
        let shotID: String
        let encoder: RunPodServerless.Endpoint
        let renderer: RunPodServerless.Endpoint
        let cleanup: () -> Void
    }

    private func makeEncoderAndRendererSession(
        wire: any HTTPTransport,
        connectPublisher: Bool = false
    ) async throws -> NativeH3TestFixture {
        let root = temporaryTestDirectory("serverless-handoff")
        let prefs = IsolatedDefaults()
        let session: StudioSession
        if connectPublisher {
            let secrets = HuggingFaceTestSecrets(["huggingface": "publisher"])
            session = StudioSession(
                preferences: prefs.defaults,
                huggingFace: huggingFaceTestConnection(secrets, HuggingFaceAuthFixture()),
                secrets: secrets,
                computeURL: root.appendingPathComponent("compute.json")
            )
            await session.huggingFace.load()
            _ = try await session.huggingFace.loadPublishingProfile()
        } else {
            session = makeTestSession(
                preferences: prefs.defaults,
                computeURL: root.appendingPathComponent("compute.json")
            )
        }
        session.gpu.provider = RunPodProvider(key: "rp_handoff_key", transport: wire)
        let encoder = try RunPodServerless.Endpoint(
            endpointID: "ep-h3-encoder", templateID: "tpl-enc",
            image: ServerlessRenderRoute.h3Encoder.image()
        )
        let renderer = try RunPodServerless.Endpoint(
            endpointID: "ep-h3-renderer", templateID: "tpl-ren",
            image: ServerlessRenderRoute.h3Renderer.image()
        )
        try prefs.defaults.set(
            JSONEncoder().encode(encoder),
            forKey: session.gpu.renderEndpointKey(.h3Encoder)
        )
        try prefs.defaults.set(
            JSONEncoder().encode(renderer),
            forKey: session.gpu.renderEndpointKey(.h3Renderer)
        )
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Scene")
        let shot = try #require(scene.shots.first)
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = {
            guard let path = String(data: $0, encoding: .utf8) else { throw CancellationError() }
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let cleanup = {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        return NativeH3TestFixture(
            session: session, project: project, sceneID: scene.id, shotID: shot.id,
            encoder: encoder, renderer: renderer, cleanup: cleanup
        )
    }

    @Test func interruptedEncoderToRendererHandoffReconcilesAutomaticallyWithoutResubmitting() async throws {
        let wire = MultiEndpointServerlessWire()
        await wire.setStatus("IN_PROGRESS", forEndpoint: "ep-h3-encoder")
        let f = try await makeEncoderAndRendererSession(wire: wire)
        defer { f.cleanup() }

        var take = TakeRecord(
            takeID: UUID(),
            shotID: f.shotID,
            sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 7, expectedFrameCount: 124, graph: [:]),
            inputs: []
        )
        take.execution.renderEndpoint = f.encoder
        take.execution.server = f.encoder.queueURL
        take.execution.promptID = "enc-job-1"
        take.execution.preparingNativeInput = true
        take.execution.state = .submitted
        take.cost.approvedHourlyRate = ServerlessRenderRoute.h3Encoder.maximumRate
        _ = try f.project.publishNewTake(take, sceneID: f.sceneID)

        var row = ComputeJob(id: take.id, kind: .render, origin: f.project.directory, state: .submitted)
        row.bookmark = Data(f.project.directory.path.utf8)
        row.request = .productionTake(sceneID: f.sceneID, shotID: f.shotID)
        row.externalEndpoint = f.encoder.queueURL
        row.remoteID = "enc-job-1"
        row.serverlessExpiry = .distantFuture
        f.session.compute.jobs.restore([row])
        // Simulate crash right after advanceToRenderer swapped the row to renderer/.preparing/nil remoteID.
        try f.session.compute.jobs.advanceToRenderer(take.id, encoderJob: "enc-job-1", endpoint: f.renderer.queueURL)

        let preparingRow = try #require(f.session.compute.jobs.records.first)
        #expect(preparingRow.state == .preparing && preparingRow.remoteID == nil)
        #expect(preparingRow.awaitsAutomaticCollection)

        // While the encoder is still running, automatic collection polls the encoder endpoint and waits.
        await f.session.collectFinishedServerlessRenders()
        #expect(await wire.statusPaths == ["/v2/ep-h3-encoder/status/enc-job-1"])
        #expect(f.session.compute.jobs.records.first?.state == .preparing)
        #expect(await wire.runPaths.isEmpty)

        // Once the encoder completes, automatic collection reconciles it without starting a renderer job.
        await wire.setStatus("COMPLETED", executionTime: 18000, forEndpoint: "ep-h3-encoder")
        await f.session.collectFinishedServerlessRenders()

        let settledTake = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: take.id)
        let settledRow = try #require(f.session.compute.jobs.records.first)
        #expect(settledTake.execution.state == .failed)
        #expect(settledRow.state == .failed)
        #expect((settledTake.cost.gpuCost ?? 0) > 0)
        #expect(settledRow.cost == settledTake.cost.gpuCost)
        #expect(!f.session.compute.keepsMacAwake)
        #expect(await wire.runPaths.isEmpty)
    }

    @Test func unsubmittedPreparingSettlesWhileAmbiguousUnknownNeverRepeatsBeforeExpiry() async throws {
        let wire = MultiEndpointServerlessWire()
        let f = try await makeEncoderAndRendererSession(wire: wire)
        defer { f.cleanup() }

        // 1. Interrupted after saveTake, before beginServerlessSubmission (state == .preparing, no POST sent).
        var unsubmitted = TakeRecord(
            takeID: UUID(),
            shotID: f.shotID,
            sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 11, expectedFrameCount: 124, graph: [:]),
            inputs: []
        )
        unsubmitted.execution.renderEndpoint = f.renderer
        unsubmitted.execution.server = f.renderer.queueURL
        unsubmitted.execution.encoderJob = "enc-paid-1"
        unsubmitted.execution.state = .unknown
        unsubmitted.cost.encoderCost = 0.04
        _ = try f.project.publishNewTake(unsubmitted, sceneID: f.sceneID)

        var prepRow = ComputeJob(id: unsubmitted.id, kind: .render, origin: f.project.directory, state: .preparing)
        prepRow.bookmark = Data(f.project.directory.path.utf8)
        prepRow.request = .productionTake(sceneID: f.sceneID, shotID: f.shotID)
        prepRow.externalEndpoint = f.renderer.queueURL
        prepRow.serverlessExpiry = .distantFuture

        // 2. Ambiguous POST (state == .unknown, no promptID, unexpired) must stay held until expiry.
        var ambiguous = TakeRecord(
            takeID: UUID(),
            shotID: f.shotID,
            sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 12, expectedFrameCount: 124, graph: [:]),
            inputs: []
        )
        ambiguous.execution.renderEndpoint = f.renderer
        ambiguous.execution.server = f.renderer.queueURL
        ambiguous.execution.state = .unknown
        _ = try f.project.publishNewTake(ambiguous, sceneID: f.sceneID)

        var unknownRow = ComputeJob(id: ambiguous.id, kind: .render, origin: f.project.directory, state: .unknown)
        unknownRow.bookmark = Data(f.project.directory.path.utf8)
        unknownRow.request = .productionTake(sceneID: f.sceneID, shotID: f.shotID)
        unknownRow.externalEndpoint = f.renderer.queueURL
        unknownRow.serverlessExpiry = .distantFuture

        f.session.compute.jobs.restore([prepRow, unknownRow])
        await f.session.collectFinishedServerlessRenders()

        let settledPrep = try #require(f.session.compute.jobs.records.first { $0.id == unsubmitted.id })
        let heldUnknown = try #require(f.session.compute.jobs.records.first { $0.id == ambiguous.id })
        #expect(settledPrep.state == .failed && settledPrep.cost == 0.04)
        #expect(heldUnknown.state == .unknown)
        #expect(await wire.runPaths.isEmpty)

        // Once the ambiguous submission expires, automatic collection settles it without resubmitting.
        var expired = heldUnknown
        expired.serverlessExpiry = .distantPast
        f.session.compute.jobs.restore([settledPrep, expired])
        await f.session.collectFinishedServerlessRenders()
        #expect(f.session.compute.jobs.records.first { $0.id == ambiguous.id }?.state == .failed)
        #expect(await wire.runPaths.isEmpty)
    }

    @Test func automaticCollectionRunsWhileTrainingPodIsBusyAndRetainedTakeBlocksDuplicateSubmit() async throws {
        let helper = RunPodServerlessTests()
        let wire = ServerlessLifecycleWire(streams: [], status: ("COMPLETED", nil, 12000))
        let f = try await helper.makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        await wire.enqueueStreams([
            .items(state: "COMPLETED", items: helper.movieStream(f.movieBytes)),
            .items(state: "COMPLETED", items: []),
        ])

        // A freshly retained take blocks a duplicate paid serverless submission until collected.
        try f.session.compute.jobs.update(f.take.id, state: .retained, detail: "Finished before stop.")
        #expect(f.session.compute.jobs.hasUncollectedRetainedTake(
            in: f.project.directory, sceneID: f.sceneID, shotID: f.shotID
        ))
        #expect(throws: StudioError.self) {
            _ = try f.session.requireServerlessComputeReady()
        }

        // Collection still proceeds automatically even while the training pod is busy (`gpu.isBusy == true`).
        f.session.gpu.isBusy = true
        await f.session.collectFinishedServerlessRenders()
        let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.take.id)
        #expect(saved.execution.state == .done && saved.outputs.count == 1)
        #expect(f.session.compute.jobs.records.first?.state == .done)
        #expect(!f.session.compute.jobs.hasUncollectedRetainedTake(
            in: f.project.directory, sceneID: f.sceneID, shotID: f.shotID
        ))
        #expect(await wire.runRequests == 0)

        // Once collected, new serverless renders are admitted again.
        _ = try f.session.requireServerlessComputeReady()
    }

    @Test func twoWayQueueAdmissionAllowsTrainingBesideRunningServerlessSequence() throws {
        let root = temporaryTestDirectory("two-way-queue")
        defer { try? FileManager.default.removeItem(at: root) }
        let renderer = try #require(URL(string: "https://api.runpod.ai/v2/render"))
        let encoder = try #require(URL(string: "https://api.runpod.ai/v2/encode"))

        var shot1 = ComputeJob(kind: .render, origin: root, state: .running)
        shot1.bookmark = Data()
        shot1.externalEndpoint = renderer
        shot1.remoteID = "render-1"
        shot1.request = .productionTake(sceneID: "scene", shotID: "a")

        var training = ComputeJob(kind: .training, origin: root, state: .waiting)
        training.bookmark = Data()

        var shot2 = ComputeJob(kind: .render, origin: root, state: .waiting)
        shot2.bookmark = Data()
        shot2.request = .productionTake(sceneID: "scene", shotID: "b")

        let list = ComputeJobList(records: [shot1, training, shot2])
        list.resolveBookmark = { _ in root }

        // 1. Waiting training job does not block Shot 2's overlapping sequence preparation.
        try list.dispatch(
            shot2.id, podID: nil, external: encoder, ceiling: nil, spend: nil, preparingAfter: shot1.id
        )
        #expect(list.records.first { $0.id == shot2.id }?.state == .preparing)

        // 2. Training dispatches onto its own pod while Shot 1 & Shot 2 occupy the serverless lane.
        try list.dispatch(training.id, podID: "training-pod", external: nil, ceiling: 5, spend: 0)
        #expect(list.records.first { $0.id == training.id }?.state == .preparing)
    }

    @Test func trainingPodStoppingDoesNotBreakNativeSequenceHandoffOrLeaveRunningQuit() async throws {
        let prefs = IsolatedDefaults()
        let root = temporaryTestDirectory("pod-stop-sequence")
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let session = makeTestSession(
            preferences: prefs.defaults,
            computeURL: root.appendingPathComponent("compute.json")
        )
        _ = try await connectComputePod(to: session)
        session.compute.jobs.resolveBookmark = { _ in root }

        let encoder = try #require(URL(string: "https://api.runpod.ai/v2/encode"))
        let renderer = try #require(URL(string: "https://api.runpod.ai/v2/render"))

        var shot1 = ComputeJob(kind: .render, origin: root, state: .running)
        shot1.bookmark = Data()
        shot1.externalEndpoint = renderer
        shot1.remoteID = "render-1"
        shot1.request = .productionTake(sceneID: "scene", shotID: "a")

        var shot2 = ComputeJob(kind: .render, origin: root, state: .waiting)
        shot2.bookmark = Data()
        shot2.request = .productionTake(sceneID: "scene", shotID: "b")
        session.compute.jobs.restore([shot1, shot2])

        // Simulate training pod idle/budget stop starting mid-sequence.
        session.gpu.isStopping = true
        try session.compute.jobs.dispatch(
            shot2.id, podID: nil, external: encoder, ceiling: nil, spend: nil, preparingAfter: shot1.id
        )
        try session.compute.jobs.update(shot2.id, state: .running, remoteID: "enc-2")
        try session.compute.jobs.update(shot1.id, state: .done)
        try session.compute.jobs.advanceToRenderer(shot2.id, encoderJob: "enc-2", endpoint: renderer)
        #expect(session.compute.jobs.records.first { $0.id == shot2.id }?.state == .preparing)

        // savedRendersForClose still allows Leave both running during .preparing and after stopRequested.
        session.gpu.isStopping = false
        var active1 = shot1
        active1.state = .running
        active1.stopRequested = true
        var active2 = try #require(session.compute.jobs.records.first { $0.id == shot2.id })
        active2.state = .preparing
        active2.remoteID = nil
        session.compute.jobs.restore([active1, active2])

        let saved = try #require(session.compute.savedRendersForClose)
        #expect(saved.count == 2)
        let work = session.runningWork(for: .quit)
        #expect(work.offerKeepRunning)
        #expect(work.serverlessNotice?.contains("No job ID") == false)
    }

    @Test func independentTrainingPodStopAndCascadingSequenceStopAndLeaveRunningEncode() async throws {
        prohibitActivation()
        let wire = MultiEndpointServerlessWire()
        let f = try await makeEncoderAndRendererSession(wire: wire)
        defer { f.cleanup() }
        _ = try await connectComputePod(to: f.session)
        // Keep RunPodProvider wired to our MultiEndpointServerlessWire while pod stays running.
        f.session.gpu.provider = RunPodProvider(key: "rp_handoff_key", transport: wire)
        f.session.gpuKeysLoadedFor = f.session.gpu
        try f.session.gpu.preferences.set(
            JSONEncoder().encode(f.encoder),
            forKey: f.session.gpu.renderEndpointKey(.h3Encoder)
        )
        try f.session.gpu.preferences.set(
            JSONEncoder().encode(f.renderer),
            forKey: f.session.gpu.renderEndpointKey(.h3Renderer)
        )

        var shot1 = ComputeJob(kind: .render, origin: f.project.directory, state: .running)
        shot1.bookmark = Data(f.project.directory.path.utf8)
        shot1.request = .productionTake(sceneID: f.sceneID, shotID: f.shotID)
        shot1.externalEndpoint = f.renderer.queueURL
        shot1.remoteID = "ren-1"

        var shot2 = ComputeJob(kind: .render, origin: f.project.directory, state: .running)
        shot2.bookmark = Data(f.project.directory.path.utf8)
        shot2.request = .productionTake(sceneID: f.sceneID, shotID: "shot-2")
        shot2.externalEndpoint = f.encoder.queueURL
        shot2.remoteID = "enc-2"
        f.session.compute.jobs.restore([shot1, shot2])

        // 1. ComputeView surfaces independent Stop training pod when both pod and serverless are active.
        let computeControls = ShotControls(
            content: ComputeView(session: f.session),
            size: CGSize(width: 960, height: 760)
        )
        try await computeControls.requireText("Stop training pod")
        computeControls.close()

        // 2. Stopping only the training pod does not cancel a serverless `usesPod: false` task.
        let started = AsyncStream<Void>.makeStream()
        var serverlessCancelled = false
        f.session.perform("Following serverless", usesPod: false) {
            started.continuation.yield(())
            do {
                try await Task.sleep(for: .seconds(30))
            } catch {
                serverlessCancelled = true
            }
        }
        var waitStart = started.stream.makeAsyncIterator()
        _ = await waitStart.next()
        await f.session.stopTrainingPodOnly()
        #expect(!serverlessCancelled)
        #expect(f.session.compute.hasServerlessWork)
        f.session.task?.cancel()
        await f.session.task?.value

        // 3. Requesting stop on Shot 1 renderer immediately cascades cancel to Shot 2's overlapping encoder.
        try await f.session.requestHubStop(shot1.id)
        let cancels = await wire.cancelPaths
        #expect(cancels.contains("/v2/ep-h3-renderer/cancel/ren-1"))
        #expect(cancels.contains("/v2/ep-h3-encoder/cancel/enc-2"))
        #expect(f.session.compute.jobs.records.first { $0.id == shot2.id }?.stopRequested == true)
    }

    @Test func leaveRunningQuitPreservesInFlightNativeEncoderWithoutCancelling() async throws {
        let wire = MultiEndpointServerlessWire()
        let entered = AsyncStream<Void>.makeStream()
        await wire.holdStream(notifying: entered.continuation)
        let f = try await makeEncoderAndRendererSession(wire: wire, connectPublisher: true)
        defer { f.cleanup() }
        let owner = try #require(f.session.huggingFace.username)

        let hub = RenderHub(token: "read-only", transport: wire)
        let cache = try NativeH3Cache(
            repo: RepoID("\(owner)/" + NativeH3Cache.name),
            writer: HubClient(token: "write", transport: wire),
            reader: HubClient(token: "read-only", transport: wire)
        )
        var project = f.project
        var scene = try #require(project.scenes.first)
        scene.shots[0].frameCount = 124
        scene.shots[0].canvas = ShotCanvas(width: 640, height: 1120)
        let boat = project.newAsset(name: "Boat", role: .character)
        try project.storeAsset(boat)
        _ = try writeTestRefPackBuild(
            in: project.directory, slug: boat.slug, name: boat.name, role: .character, buildID: "one", latentEdge: 32
        )
        var plan = ShotPlan(
            writtenShot: "Walk across the rain-slick street.",
            routes: [.init(slug: boat.slug, buildID: "one")],
            requestedSeconds: 5
        )
        plan.controls[ShotPlan.megapixels.fieldID] = .double(0.7)
        let fit = try #require(NativeH3Shot(shot: scene.shots[0], plan: plan, project: project))
        func makeInput(_ seed: Int) async throws -> NativeH3Input {
            var seeded = plan
            seeded.fixedSeed = seed
            var take = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: seeded, catalog: .bundled(),
                adapterFolder: { _ in throw CancellationError() }
            )
            try fit.prepare(&take)
            let pins = Dictionary(uniqueKeysWithValues: take.requiredHubDigests.map {
                ($0, RenderHubFile(url: "https://example.invalid/pack", sha256: $0, bytes: 100))
            })
            let payload = try take.prepareHubTake(files: pins, directory: project.directory)
            return try NativeH3Input(take: take, payload: payload)
        }
        let inputs = try await [makeInput(5), makeInput(6)]
        f.session.perform("Rendering sequence", usesPod: false) {
            defer { entered.continuation.finish() }
            try await f.session.renderNative(
                inputs, project: project, sceneID: f.sceneID, cache: cache,
                account: f.session.gpu.runpodKeyFingerprint, hub: hub, checkedRoute: .h3Renderer
            )
        }
        var signal = entered.stream.makeAsyncIterator()
        try #require(await signal.next() != nil)
        #expect(await f.session.carryOut(.keepRunning))
        #expect(await wire.cancelPaths.isEmpty)
        #expect(f.session.errorMessage == nil)
        let row = try #require(f.session.compute.jobs.records.first { $0.id == inputs[0].take.id })
        #expect(row.remoteID == "rp-run-1" && row.state.occupiesGPU)
    }
}
