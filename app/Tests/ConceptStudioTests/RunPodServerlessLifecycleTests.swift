import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// Stateful RunPod serverless wire for app-level `StudioSession+HubRender` lifecycle tests.
private actor ServerlessLifecycleWire: HTTPTransport {
    enum StreamReply: Sendable {
        case items(state: String, items: [JSONValue])
        case fail(URLError.Code)
        case holdUntilCancelled(AsyncStream<Void>.Continuation)
    }

    private(set) var runRequests = 0
    private(set) var cancelRequests = 0
    private(set) var streamRequests = 0
    private(set) var statusRequests = 0
    private var streamQueue: [StreamReply]
    private var statusReply: (state: String, error: String?, executionTime: Int?)

    init(
        streams: [StreamReply],
        status: (state: String, error: String?, executionTime: Int?) = ("IN_PROGRESS", nil, nil)
    ) {
        streamQueue = streams
        statusReply = status
    }

    func setStatus(_ state: String, error: String? = nil, executionTime: Int? = nil) {
        statusReply = (state, error, executionTime)
    }

    func enqueueStreams(_ replies: [StreamReply]) {
        streamQueue.append(contentsOf: replies)
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path ?? ""
        if path.hasSuffix("/catalog/gpus") {
            let body = #"{"gpus":[{"id":"other","price":{"serverless":4}},{"id":"fixture","price":{"serverless":1.34}}]}"#
            return HTTPResponse(status: 200, body: Data(body.utf8))
        }
        if method == "POST", path.hasSuffix("/templates") {
            return HTTPResponse(status: 200, body: Data(#"{"id":"fixture-template"}"#.utf8))
        }
        if method == "POST", path.hasSuffix("/graphql") {
            return HTTPResponse(status: 200, body: Data(#"{"data":{"saveEndpoint":{"id":"fixture-endpoint"}}}"#.utf8))
        }
        if method == "POST", path.hasSuffix("/run") {
            runRequests += 1
            return HTTPResponse(status: 200, body: Data(#"{"id":"rp-reconnect-1"}"#.utf8))
        }
        if method == "POST", path.contains("/cancel/") {
            cancelRequests += 1
            return HTTPResponse(status: 200, body: Data(#"{"status":"IN_PROGRESS"}"#.utf8))
        }
        if method == "GET", path.contains("/stream/") {
            streamRequests += 1
            let next = streamQueue.isEmpty ? StreamReply.items(state: statusReply.state, items: [])
                : streamQueue.removeFirst()
            switch next {
            case let .fail(code):
                throw URLError(code)
            case let .holdUntilCancelled(entered):
                let held = AsyncStream<Void>.makeStream()
                entered.yield(())
                var events = held.stream.makeAsyncIterator()
                _ = await events.next()
                try Task.checkCancellation()
                throw StudioError.message("The stream ended without cancellation.")
            case let .items(state, items):
                let wrapped: [JSONValue] = items.map { .object(["output": $0]) }
                let payload: JSONObject = ["status": .string(state), "stream": .array(wrapped)]
                return HTTPResponse(status: 200, body: JSONValue.object(payload).pythonDumpsData())
            }
        }
        if method == "GET", path.contains("/status/") {
            statusRequests += 1
            if statusReply.state == "UNREACHABLE" { throw URLError(.notConnectedToInternet) }
            var payload: JSONObject = ["status": .string(statusReply.state)]
            if let error = statusReply.error { payload["error"] = .string(error) }
            if let ms = statusReply.executionTime { payload["executionTime"] = .int(ms) }
            return HTTPResponse(status: 200, body: JSONValue.object(payload).pythonDumpsData())
        }
        return HTTPResponse(status: 500, body: Data(#"{"error":"unexpected request"}"#.utf8))
    }
}

extension RunPodServerlessTests {
    private struct ServerlessTakeFixture {
        let root: URL
        let preferences: IsolatedDefaults
        let session: StudioSession
        let project: ProductionProject
        let sceneID: String
        let shotID: String
        let take: TakeRecord
        let endpoint: RunPodServerless.Endpoint
        let movieBytes: Data

        func cleanup() {
            preferences.remove()
            try? FileManager.default.removeItem(at: root)
        }
    }

    private func makeServerlessTakeFixture(
        wire: ServerlessLifecycleWire, jobID: String = "rp-job-1"
    ) async throws -> ServerlessTakeFixture {
        let root = temporaryTestDirectory("c2-serverless-lifecycle")
        let preferences = IsolatedDefaults()
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = {
            URL(fileURLWithPath: String(bytes: $0, encoding: .utf8) ?? "")
        }
        session.gpu.provider = RunPodProvider(key: "rpa_c2_fixture", transport: wire)

        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Station")
        let shot = try #require(scene.shots.first)
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(
            for: .init(scene: "A train arrives in the rain.", seconds: 5, shotCount: 1, seed: 42),
            stage: .generateOnly,
            branches: [.manualPrompts],
            overrides: [
                .init(node: "35", input: "shots_json"): .string(#"[{"text":"A train arrives.","seconds":5}]"#),
            ]
        )
        let route = try H3VideoVariant(graph: nodes)
        #expect(route == .fl2va)
        let endpoint = RunPodServerless.Endpoint(
            endpointID: "ep-c2",
            templateID: "tpl-c2",
            image: H3VideoVariant.renderImage
        )
        try session.gpu.preferences.set(
            JSONEncoder().encode(endpoint),
            forKey: session.gpu.renderEndpointKey(route)
        )

        var take = TakeRecord(
            takeID: UUID(),
            shotID: shot.id,
            sceneRevision: scene.revision,
            request: TakeRequest(recipeID: .clip, seed: 42, expectedFrameCount: 124, graph: nodes),
            inputs: []
        )
        take.execution.renderEndpoint = endpoint
        take.execution.server = endpoint.queueURL
        if jobID == "rp-reconnect-1" {
            let client = RunPodServerless(key: "rpa_c2_fixture", transport: wire, render: route)
            let accepted = try await client.submit(["graph": .object(nodes)], to: endpoint)
            try #require(accepted == jobID)
        }
        take.execution.promptID = jobID
        take.execution.state = .submitted
        take.execution.submittedAt = Date()
        take.cost.approvedHourlyRate = 2.50
        try session.compute.jobs.enqueueTakes([take], sceneID: scene.id, in: project, budget: nil)
        try session.compute.jobs.dispatch(take.id, podID: nil, external: endpoint.queueURL, ceiling: nil, spend: nil)
        try session.compute.jobs.update(take.id, state: .submitted, remoteID: jobID, detail: "Queued on RunPod.")

        let clipURL = root.appendingPathComponent("fixture-clip-124.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: clipURL)
        let movieBytes = try Data(contentsOf: clipURL)
        return ServerlessTakeFixture(
            root: root, preferences: preferences, session: session, project: project,
            sceneID: scene.id, shotID: shot.id, take: take, endpoint: endpoint, movieBytes: movieBytes
        )
    }

    @Test func serverlessQueueTracksTheRateWithoutApplyingARentalCap() async throws {
        let f = try await makeServerlessTakeFixture(wire: ServerlessLifecycleWire(streams: []))
        defer { f.cleanup() }
        let job = try #require(f.session.compute.jobs.records.first)
        let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: job.id)
        #expect(job.budget == nil && job.ceiling == nil)
        #expect(saved.cost.appliedJobCap == nil)
        #expect(saved.cost.approvedHourlyRate == 2.50)
        let rental = TakeRecord(
            takeID: UUID(), shotID: f.shotID, sceneRevision: f.take.sceneRevision, request: f.take.request, inputs: []
        )
        let fresh = ComputeJobTests.withGrants()
        #expect(throws: StudioError.self) {
            try fresh.enqueueTakes([rental], sceneID: f.sceneID, in: f.project, budget: nil)
        }
        try fresh.enqueueTakes([rental], sceneID: f.sceneID, in: f.project, budget: 1)
        #expect(fresh.records.first?.budget == 1)
    }

    private func fixtureClipBytes() throws -> Data {
        let clipDir = temporaryTestDirectory("c2-clip-source")
        try FileManager.default.createDirectory(at: clipDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: clipDir) }
        let clipURL = clipDir.appendingPathComponent("clip.mp4")
        try ProductionMovieFixture.copy(frames: 124, to: clipURL)
        return try Data(contentsOf: clipURL)
    }

    /// The movie worker streams raw chunks. The builder uses deflate for RefPack files.
    private func movieStream(_ data: Data, corrupt: Bool = false, missing: Bool = false) -> [JSONValue] {
        let chunk = 256
        let count = (data.count + chunk - 1) / chunk
        var items: [JSONValue] = []
        for i in 0 ..< count where !missing || i != 0 {
            let bytes = data[(i * chunk) ..< min(data.count, (i + 1) * chunk)]
            items.append(.object([
                "path": .string("take.mp4"), "chunk": .int(i), "chunks": .int(count),
                "data": .string(bytes.base64EncodedString()),
            ]))
        }
        let digest = corrupt ? String(repeating: "0", count: 64) : sha256(data)
        items.append(.object(["files": .array([.object([
            "path": .string("take.mp4"), "size": .int(data.count), "sha256": .string(digest),
        ])])]))
        return items
    }

    @Test(arguments: [true, false])
    func fullyDownloadedMovieCanBeCollectedOfflineAfterEndpointReplacement(didDrain: Bool) async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let fixture = try await makeServerlessTakeFixture(wire: wire)
        defer { fixture.cleanup() }
        let output = try fixture.project.attemptFolder(fixture.take, sceneID: fixture.sceneID)
            .appendingPathComponent("outputs")
        var pages = try ServerlessMovie(output: output)
        try pages.save(movieStream(fixture.movieBytes))
        if didDrain { try pages.finish() }
        var interrupted = fixture.session.compute.jobs.records
        let index = try #require(interrupted.firstIndex { $0.id == fixture.take.id })
        interrupted[index].state = .unknown
        interrupted[index].remoteID = nil
        fixture.session.compute.jobs.restore(interrupted)
        fixture.session.gpu.provider = nil
        try await fixture.session.followHubRender(fixture.take, project: fixture.project, sceneID: fixture.sceneID)
        let saved = try fixture.project.take(sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id)
        #expect(saved.execution.state == .done)
        #expect(fixture.session.compute.jobs.records[index].remoteID == fixture.take.execution.promptID)
        #expect(await wire.runRequests == 0)
        #expect(await wire.streamRequests == 0)
        #expect(await wire.statusRequests == 0)
    }

    @Test func interruptedMovieWithDuplicateChunksReachesTerminalVerification() async throws {
        let wire = ServerlessLifecycleWire(streams: [], status: ("COMPLETED", nil, nil))
        let fixture = try await makeServerlessTakeFixture(wire: wire)
        defer { fixture.cleanup() }
        let output = try fixture.project.attemptFolder(fixture.take, sceneID: fixture.sceneID)
            .appendingPathComponent("outputs")
        var pages = try ServerlessMovie(output: output)
        let items = movieStream(fixture.movieBytes)
        try pages.save(items)
        try pages.save([items[0]])

        await #expect(throws: StudioError.self) {
            try await fixture.session.followHubRender(fixture.take, project: fixture.project, sceneID: fixture.sceneID)
        }
        let saved = try fixture.project.take(sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id)
        let row = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        #expect(saved.execution.state == .failed)
        #expect(row.state == .failed)
        #expect(row.detail.contains("inconsistent movie parts"))
        #expect(await wire.runRequests == 0)
        #expect(await wire.streamRequests == 2)
    }

    @Test(arguments: ["CANCELLED", "FAILED", "TIMED_OUT"])
    func terminalStreamWinsWhenStatusIsUnavailable(_ state: String) async throws {
        let wire = ServerlessLifecycleWire(
            streams: [.items(state: state, items: [])], status: ("UNREACHABLE", nil, nil)
        )
        let fixture = try await makeServerlessTakeFixture(wire: wire)
        defer { fixture.cleanup() }
        let jobs = fixture.session.compute.jobs
        let row = try #require(jobs.records.first)
        fixture.session.checkComputeJob(row)
        await fixture.session.task?.value
        let saved = try fixture.project.take(sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id)
        #expect(saved.execution.state == .failed)
        #expect(saved.execution.failure?.contains(state) == true)
        #expect(jobs.records.first?.state == .failed)
        #expect(saved.cost.gpuCost == nil && jobs.records.first?.cost == nil)
        #expect(await wire.statusRequests == 1)
        #expect(await wire.runRequests == 0)
    }

    @Test func missingSubmissionIDExpiresOnceWithoutResubmission() async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        let jobs = f.session.compute.jobs
        var row = try #require(jobs.records.first)
        row.remoteID = nil
        row.state = .unknown
        var take = f.take
        take.execution.promptID = nil
        take.execution.state = .unknown
        try f.project.saveTake(take, sceneID: f.sceneID)
        for expired in [false, true] {
            row.serverlessExpiry = Date().addingTimeInterval(expired ? -60 : 60)
            jobs.restore([row])
            f.session.checkComputeJob(row)
            await f.session.task?.value
            let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: take.id)
            #expect(saved.execution.state == (expired ? .failed : .unknown))
            #expect(jobs.records.first?.state == saved.execution.state)
        }
        #expect(await wire.runRequests == 0)
        #expect(await wire.streamRequests == 0)
    }

    @Test(arguments: ["IN_PROGRESS", "COMPLETED", "CANCELLED"])
    func stopEverythingRecoversTheIDFromTheTakeBeforeStop(_ status: String) async throws {
        let wire = ServerlessLifecycleWire(streams: [], status: (status, nil, 7200))
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        var row = try #require(f.session.compute.jobs.records.first)
        row.remoteID = nil
        row.state = .unknown
        row.serverlessExpiry = Date.distantPast
        f.session.compute.jobs.restore([row])
        #expect(f.session.hasStoppableCloudWork)
        await f.session.stopEverything()
        let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.take.id)
        let updated = try #require(f.session.compute.jobs.records.first)
        #expect(updated.remoteID == f.take.execution.promptID)
        #expect(updated.stopRequested == true)
        #expect(await wire.cancelRequests == 1)
        #expect(await wire.runRequests == 0)
        #expect(f.session.hasStoppableCloudWork == (status == "IN_PROGRESS"))
        if status != "IN_PROGRESS" {
            #expect(updated.state == (status == "COMPLETED" ? .retained : .failed))
            #expect(saved.execution.state == updated.state)
            #expect(updated.cost == 0.005)
        }
    }

    @Test func mismatchedReceiptNeverQueriesOrStopsAnotherJob() async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let fixture = try await makeServerlessTakeFixture(wire: wire)
        defer { fixture.cleanup() }
        var other = fixture.take
        other.execution.promptID = "different"
        await #expect(throws: StudioError.self) {
            try await fixture.session.followHubRender(other, project: fixture.project, sceneID: fixture.sceneID)
        }
        #expect(await wire.streamRequests == 0)
        #expect(await wire.cancelRequests == 0)
    }

    @Test(arguments: ["IN_PROGRESS", "NEW_PROVIDER_STATE"])
    func lostStreamResponseReconnectsToOriginalJobAndCollectsMovieWithoutResubmitting(
        _ firstStatus: String
    ) async throws {
        let movieBytes = try fixtureClipBytes()
        let allItems = movieStream(movieBytes)
        try #require(allItems.count >= 3)
        let firstPage = Array(allItems.prefix(1))
        let remainingPages = Array(allItems.dropFirst(1))

        let wire = ServerlessLifecycleWire(
            streams: [
                .items(state: firstStatus, items: firstPage),
                .fail(.networkConnectionLost),
            ],
            status: ("IN_PROGRESS", nil, nil)
        )
        let fixture = try await makeServerlessTakeFixture(wire: wire, jobID: "rp-reconnect-1")
        defer { fixture.cleanup() }

        // First collection drops after persisting page 0; take and Compute both enter `.unknown`.
        await #expect(throws: URLError.self) {
            try await fixture.session.followHubRender(fixture.take, project: fixture.project, sceneID: fixture.sceneID)
        }
        let afterDropTake = try fixture.project.take(
            sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id
        )
        let afterDropJob = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        #expect(afterDropTake.execution.state == .unknown)
        #expect(afterDropJob.state == .unknown)
        #expect(afterDropJob.remoteID == "rp-reconnect-1")
        let streamFolder = try fixture.project.attemptFolder(afterDropTake, sceneID: fixture.sceneID)
            .appendingPathComponent("outputs/.stream")
        let persistedPages = try FileManager.default.contentsOfDirectory(atPath: streamFolder.path)
        #expect(persistedPages == ["000000000.json"])

        // Reconnect through Compute's Check job flow: collects remaining pages without any new submission.
        await wire.enqueueStreams([
            .items(state: "COMPLETED", items: remainingPages),
            .items(state: "COMPLETED", items: []),
        ])
        await wire.setStatus("COMPLETED", error: nil, executionTime: 18000)
        fixture.session.checkComputeJob(afterDropJob)
        await fixture.session.task?.value

        #expect(fixture.session.errorMessage == nil)
        #expect(await wire.runRequests == 1)
        let finishedTake = try fixture.project.take(
            sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id
        )
        let finishedJob = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        #expect(finishedTake.execution.state == .done)
        #expect(finishedJob.state == .done)
        let output = try #require(finishedTake.completedMovie)
        let savedURL = fixture.project.directory.appendingPathComponent(output.relativePath)
        #expect(try Data(contentsOf: savedURL) == movieBytes)
        let expectedCost = 2.50 * 18000.0 / 3_600_000.0
        #expect(finishedTake.cost.gpuCost == expectedCost)
        #expect(finishedJob.cost == expectedCost)
        #expect(!FileManager.default.fileExists(atPath: streamFolder.path))
    }

    @Test func cancellingRunningServerlessJobDistinguishesStopRequestFromConfirmedRemoteState() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let wire = ServerlessLifecycleWire(
            streams: [.holdUntilCancelled(entered.continuation)],
            status: ("IN_PROGRESS", nil, nil)
        )
        let fixture = try await makeServerlessTakeFixture(wire: wire, jobID: "rp-cancel-1")
        defer { fixture.cleanup() }

        fixture.session.perform("Following the accepted job") {
            defer { entered.continuation.finish() }
            try await fixture.session.followHubRender(fixture.take, project: fixture.project, sceneID: fixture.sceneID)
        }
        var events = entered.stream.makeAsyncIterator()
        let started = await events.next() != nil
        try #require(started)
        try await fixture.session.requestHubStop(fixture.take.id)
        fixture.session.cancel()
        await fixture.session.task?.value

        // While RunPod still reports IN_PROGRESS, the stop request is recorded but not marked confirmed failed.
        let pendingTake = try fixture.project.take(
            sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id
        )
        let pendingJob = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        #expect(await wire.cancelRequests == 1)
        #expect(await wire.runRequests == 0)
        #expect(pendingJob.stopRequested == true)
        #expect(pendingTake.execution.state == .unknown)
        #expect(pendingJob.state == .unknown)

        // Once RunPod confirms CANCELLED, Check job settles both saved take and Compute to `.failed`.
        await wire.setStatus("CANCELLED", error: "Cancelled by user", executionTime: 7200)
        await wire.enqueueStreams([.items(state: "CANCELLED", items: [])])
        fixture.session.checkComputeJob(pendingJob)
        await fixture.session.task?.value

        let cancelledTake = try fixture.project.take(
            sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id
        )
        let cancelledJob = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        #expect(cancelledTake.execution.state == .failed)
        #expect(cancelledJob.state == .failed)
        #expect(cancelledTake.execution.failure == "Cancelled by user")
        #expect(cancelledJob.detail == "Cancelled by user")
        #expect(cancelledTake.cost.gpuCost == 0.005)
        #expect(cancelledJob.cost == cancelledTake.cost.gpuCost)
        #expect(await wire.runRequests == 0)
    }

    @Test(arguments: [true, false])
    func corruptOrIncompleteCompletedStreamRefusesDeliveryAndNeverResubmits(corruptDigest: Bool) async throws {
        let movieBytes = try fixtureClipBytes()
        let brokenItems = movieStream(movieBytes, corrupt: corruptDigest, missing: !corruptDigest)

        let wire = ServerlessLifecycleWire(
            streams: [
                .items(state: "COMPLETED", items: brokenItems),
                .items(state: "COMPLETED", items: []),
            ],
            status: ("COMPLETED", nil, 15000)
        )
        let fixture = try await makeServerlessTakeFixture(
            wire: wire, jobID: corruptDigest ? "rp-corrupt-1" : "rp-missing-page-1"
        )
        defer { fixture.cleanup() }

        await #expect(throws: StudioError.self) {
            try await fixture.session.followHubRender(fixture.take, project: fixture.project, sceneID: fixture.sceneID)
        }
        let savedTake = try fixture.project.take(
            sceneID: fixture.sceneID, shotID: fixture.shotID, id: fixture.take.id
        )
        let job = try #require(fixture.session.compute.jobs.records.first { $0.id == fixture.take.id })
        let outputFile = try fixture.project.attemptFolder(savedTake, sceneID: fixture.sceneID)
            .appendingPathComponent("outputs/take.mp4")
        #expect(!FileManager.default.fileExists(atPath: outputFile.path))
        #expect(savedTake.outputs.isEmpty)
        #expect(savedTake.execution.state == .failed)
        #expect(savedTake.execution.failure == job.detail)
        #expect(job.detail.contains(corruptDigest ? "SHA-256" : "missing data"))
        #expect(!job.state.occupiesGPU)
        #expect(savedTake.execution.state == job.state)
        #expect(await wire.runRequests == 0)
    }
}

extension RunPodServerlessTests {
    @Test func leaveRenderingDoesNotCancelTheRemoteJob() async throws {
        let entered = AsyncStream<Void>.makeStream()
        let wire = ServerlessLifecycleWire(streams: [.holdUntilCancelled(entered.continuation)])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        let work = f.session.runningWork(for: .quit)
        #expect(work.offerKeepRunning && work.serverlessNotice != nil)
        f.session.perform("Collecting") {
            defer { entered.continuation.finish() }
            try await f.session.followHubRender(f.take, project: f.project, sceneID: f.sceneID)
        }
        var signal = entered.stream.makeAsyncIterator()
        try #require(await signal.next() != nil)
        #expect(await f.session.carryOut(.keepRunning))
        #expect(await wire.cancelRequests == 0)
        #expect(f.session.compute.jobs.records.first?.remoteID == f.take.execution.promptID)
        #expect(f.session.hasStoppableCloudWork)
    }

    @Test(arguments: ["fixture", "unknown"])
    func failedBuildTracksOnlyTheActualDeviceOnce(_ device: String) async throws {
        let item: JSONValue = .object(["stats": .object(["gpu": .string(device)]), "error": .string("refused")])
        let wire = ServerlessLifecycleWire(
            streams: [.items(state: "FAILED", items: [item])], status: ("FAILED", nil, 36000)
        )
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults, secrets: MemorySecretStore())
        session.compute.presentRefPackEndpointNotice = { true }
        let provider = RunPodProvider(key: "build-fixture", transport: wire)
        session.gpu.provider = provider
        var build = ComputeJob(kind: .referenceBuild, origin: FileManager.default.temporaryDirectory)
        do {
            _ = try await session.gpu.runServerlessReferenceBuild(
                [:], fileCount: 1, image: "worker-fixture", runpod: provider, build: &build, progress: { _ in }
            )
            Issue.record("Refused build succeeded")
        } catch {
            #expect(error.localizedDescription.contains("refused"))
        }
        let history = ComputeJobList(records: [ComputeJob(
            id: build.id,
            kind: .referenceBuild,
            origin: FileManager.default.temporaryDirectory
        )])
        try history.finishReferenceBuild(build, state: .failed, detail: "Refused")
        #expect(history.records.count == 1)
        let row = try #require(history.records.first)
        #expect(row.remoteID == "rp-reconnect-1")
        if device == "fixture" {
            let cost = try #require(row.cost)
            #expect(abs(cost - 0.0134) < 0.000001)
        } else {
            #expect(row.cost == nil)
        }
    }

    @Test(arguments: ["CANCELLED", "IN_PROGRESS"])
    func stopWaitsForARefPackOnItsOriginalAccount(_ status: String) async throws {
        let entered = AsyncStream<Void>.makeStream()
        let wire = ServerlessLifecycleWire(
            streams: [.holdUntilCancelled(entered.continuation)], status: (status, nil, nil)
        )
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults, secrets: MemorySecretStore())
        session.compute.presentRefPackEndpointNotice = { true }
        let provider = RunPodProvider(key: "build-fixture", transport: wire)
        session.gpu.provider = provider
        session.perform("Encoding") {
            defer { entered.continuation.finish() }
            var build = ComputeJob(kind: .referenceBuild, origin: FileManager.default.temporaryDirectory)
            _ = try await session.gpu.runServerlessReferenceBuild(
                [:], fileCount: 1, image: "worker-fixture", runpod: provider, build: &build, progress: { _ in }
            )
        }
        var signal = entered.stream.makeAsyncIterator()
        try #require(await signal.next() != nil)
        #expect(session.hasStoppableCloudWork)
        #expect(!session.runningWork(for: .quit).offerKeepRunning)
        session.gpu.provider = nil
        await session.stopEverything()
        #expect(await wire.cancelRequests == 1)
        #expect(await wire.statusRequests == 1)
        #expect((session.compute.unconfirmedBuildStop != nil) == (status == "IN_PROGRESS"))
        #expect(!session.compute.buildingServerless)
        #expect(session.needsCloseConfirmation == (status == "IN_PROGRESS"))
        if status == "IN_PROGRESS" {
            #expect(await !(session.carryOut(.stop(discardingPendingResult: false))))
            for choice in [StudioPromptChoice.cancel, .confirm] {
                let close = Task { await session.decideClose(.quit) }
                defer { close.cancel() }
                try #require(await eventually { session.pendingPrompt != nil })
                let prompt = try #require(session.pendingPrompt)
                #expect(!prompt.confirmIsDefault)
                #expect(prompt.message == session.compute.unconfirmedBuildStop)
                session.answer(prompt, choice)
                #expect(await (close.value != nil) == (choice == .confirm))
                #expect(session.hasStoppableCloudWork == (choice == .cancel))
                #expect(session.needsCloseConfirmation == (choice == .cancel))
            }
            #expect(await wire.cancelRequests == 1)
        }
    }
}
