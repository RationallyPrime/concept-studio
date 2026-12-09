import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// Use the actual production queue entry point. Both the rental provider and Comfy are local scripts.
@MainActor
private struct OperationFixture {
    let project: ProductionProject
    let scene: String
    let studio: StudioSession
    let backend = CockpitRentalWire()
    let take: TakeRecord
    let registry = """
    {"RTXVideoSuperResolution":{},"StudioUpscalePlacement":{"input":{"required":{"source":["STRING"],"scale":[[2]]}}}}
    """

    init() async throws {
        var made = try ProductionProject.create(at: temporaryTestDirectory("production-operation"))
        let scene = try made.createScene(named: "Finish")
        let shot = try #require(scene.shots.first)
        project = made
        self.scene = scene.id
        let (prefs, _) = try temporaryPreferences()
        studio = makeTestSession(preferences: prefs)
        let rental = CockpitPodRentalTests.model(prefs, wire: backend)
        studio.compute.rental = rental
        studio.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        studio.compute.jobs.resolveBookmark = { _ in made.directory }
        studio.compute.jobs.permitsDispatch = { id, external in id == "exact123" && external == nil }
        studio.compute.jobs.ready = {}
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        let media = TakeMedia(
            startSeconds: 0,
            frameCount: 4,
            frameRateNumerator: 24,
            frameRateDenominator: 1,
            durationSeconds: 4.0 / 24,
            presentationTimes: (0 ..< 4).map { Double($0) / 24 },
            width: 32,
            height: 16,
            audioTracks: 0
        )
        let finish = SceneFinish(
            placementID: UUID(),
            sourceTakeID: UUID(),
            sourceDigest: "source",
            trim: 0 ..< 4,
            settings: .upscale,
            media: media
        )
        var take = TakeRecord(
            takeID: UUID(),
            shotID: shot.id,
            sceneRevision: 1,
            request: finish.request(source: "trim.mov"),
            inputs: []
        )
        take.finish = finish
        self.take = take
    }

    var quote: ProductionOperationQuote {
        get throws { try #require(ProductionOperationQuote(rental: studio.compute.rental)) }
    }

    func queue(_ quote: ProductionOperationQuote, _ wire: URLSession) async throws {
        try await studio.queueProductionOperation(take, sceneID: scene, in: project, quote: quote, transport: wire)
    }

    func clean() {
        try? FileManager.default.removeItem(at: project.directory)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionFinishRejectsMissingCapabilitiesAndChangedQuoteBeforeQueue() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let quote = try f.quote
        let missingModel = f.registry.replacingOccurrences(of: "[[2]]", with: "[[]]")
        let wire = CockpitComfyTestProtocol.session(replies: [.init("{}"), .init(missingModel)])
        defer { wire.invalidateAndCancel() }
        for _ in 0 ..< 2 {
            await #expect(throws: StudioError.self) { try await f.queue(quote, wire) }
        }
        f.studio.compute.rental.spendingLimit = quote.budget / 2
        await #expect(throws: StudioError.self) { try await f.queue(quote, wire) }
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.path } } ==
            ["/object_info", "/object_info"])
        #expect(f.studio.compute.jobs.records.isEmpty)
        #expect(try f.project.finishes(sceneID: f.scene).isEmpty)
        #expect(await f.backend.requests.filter { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods" }.count == 1)
    }

    @Test func productionFinishRechecksNodesBeforeGuardAndKeepsItsOwnReceipt() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let wire = CockpitComfyTestProtocol.session(replies: [.init(f.registry), .init("{}")])
        defer { wire.invalidateAndCancel() }
        let quote = try f.quote
        try await f.queue(quote, wire)
        let jobs = f.studio.compute.jobs
        let queued = try #require(jobs.records.first)
        #expect(queued.operationTitle == f.take.finish?.title)
        #expect(queued.request == .productionFinish(sceneID: f.scene, shotID: f.take.shotID))
        #expect(queued.budget == quote.budget && queued.ceiling == quote.budget)
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.take.shotID).isEmpty)
        let rental = f.studio.compute.rental
        let endpoint = try #require(rental.readyURL)
        try jobs.dispatch(f.take.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        let renderer = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: endpoint,
            jobs: jobs,
            session: wire
        )
        var approved = false
        await #expect(throws: StudioError.self) {
            try await renderer.submit(f.take, rental: rental) { approved = true }
        }
        #expect(!approved)
        let saved = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(saved.execution.state == .failed && saved.execution.submittedAt == nil)
        #expect(saved.cost.operationQuote == quote && saved.cost.quoteBasis == quote.description)
        #expect(saved.cost.quotedJobUSD == nil && saved.cost.gpuCost == nil)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.allSatisfy { $0.httpMethod == "GET" } })
    }

    @Test(arguments: ["ceiling", "endpoint", "pod"])
    func productionFinishRefusesADifferentAdmissionBeforeStaging(_ change: String) async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let wire = CockpitComfyTestProtocol.session(replies: [.init(f.registry)])
        defer { wire.invalidateAndCancel() }
        let quote = try f.quote
        try await f.queue(quote, wire)
        let jobs = f.studio.compute.jobs
        jobs.permitsDispatch = { _, _ in true }
        let rental = f.studio.compute.rental
        let endpoint = try #require(change == "endpoint" ? URL(string: "https://other.invalid") : rental.readyURL)
        try jobs.dispatch(
            f.take.id,
            podID: change == "pod" ? "other" : quote.podID,
            ceiling: change == "ceiling" ? quote.budget + 1 : quote.budget,
            spend: 0
        )
        let renderer = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: endpoint,
            jobs: jobs,
            session: wire
        )
        await #expect(throws: StudioError.self) {
            try await renderer
                .submit(f.take, rental: rental) { Issue.record("An unquoted admission reached the guard") }
        }
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.path } } == ["/object_info"])
        #expect(try f.project.finish(sceneID: f.scene, id: f.take.id).execution.submittedAt == nil)
    }

    @Test func productionFinishTracksOneSubmissionUntilTheTrimmedOutputIsRecorded() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(f.registry), .init(f.registry), .init(#"{"prompt_id":"finish1"}"#),
            .init("""
            {"finish1":{"status":{"completed":true},"outputs":{"71":{"files":[
            {"filename":"upscaled.mov","subfolder":"production","type":"output"}]}}}}
            """), .init(failure: .networkConnectionLost),
        ])
        defer { wire.invalidateAndCancel() }
        let quote = try f.quote
        try await f.queue(quote, wire)
        let jobs = f.studio.compute.jobs
        try jobs.dispatch(f.take.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        let rental = f.studio.compute.rental
        let endpoint = try #require(rental.readyURL)
        let renderer = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: endpoint,
            jobs: jobs,
            session: wire
        )
        await #expect(throws: StudioError.self) {
            try await renderer.submit(f.take, rental: rental, approve: {})
        }
        let interrupted = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(interrupted.execution.submittedAt != nil && interrupted.execution.promptID == "finish1")
        #expect(jobs.records.first?.state == .collecting && interrupted.outputs.isEmpty)
        let submitted = try #require(interrupted.request.submittedPath)
        let body = try Data(contentsOf: f.project.directory.appendingPathComponent(submitted))
        #expect(CockpitComfyTestProtocol.script
            .withLock { $0.requests.filter { $0.httpMethod == "POST" }.map(\.httpBody) } == [body])
        let movie = f.project.directory.appendingPathComponent("delivered.mov")
        try ProductionMovieFixture.copyNumbered(first: 8, frames: 4, to: movie)
        let recovery = try CockpitComfyTestProtocol.session(replies: [
            .init(status: 200, headers: ["Content-Type": "video/quicktime"], body: Data(contentsOf: movie)),
        ])
        defer { recovery.invalidateAndCancel() }
        let resumed = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: endpoint,
            jobs: jobs,
            session: recovery
        )
        try await resumed.resume(f.take)
        try await resumed.resume(f.take)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.path } } == ["/view"])
        let saved = try f.project.finish(sceneID: f.scene, id: f.take.id)
        let output = try #require(saved.playableOutput)
        #expect(saved.finish == f.take.finish && jobs.records.first?.state == .done)
        #expect(output.relativePath.hasPrefix("scenes/\(f.scene)/finishes/\(f.take.id.uuidString)/outputs/"))
        #expect(try output.digest == (RunArtifacts.sha256(of: movie)))
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.take.shotID).isEmpty)
    }

    @Test func productionFinishCancelledTrackerRetainsItsSubmittedPrompt() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let quote = try f.quote
        let rental = f.studio.compute.rental
        let endpoint = try #require(rental.readyURL)
        let jobs = f.studio.compute.jobs
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(f.registry), .init(f.registry), .init(#"{"prompt_id":"p"}"#),
            .init(#"{"p":{"status":{"completed":false}}}"#),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.queue(quote, wire)
        try jobs.dispatch(f.take.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        let renderer = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: endpoint,
            jobs: jobs,
            session: wire
        )
        let task = Task { try await renderer.submit(f.take, rental: rental, approve: {}) }
        defer { task.cancel() }
        try #require(await eventually(within: 3) {
            CockpitComfyTestProtocol.script.withLock { $0.requests.last?.url?.path == "/history/p" }
        })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let awaiting = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(awaiting.execution.promptID == "p" && awaiting.execution.submittedAt != nil)
        #expect(jobs.records.first?.state == .submitted && awaiting.outputs.isEmpty)
        #expect(CockpitComfyTestProtocol.script
            .withLock { $0.requests.filter { $0.url?.path == "/prompt" }.count } == 1)
    }

    @Test func productionFinishStagesMovieInGuardedChunksOnTheApprovedLease() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let file = f.project.directory.appendingPathComponent("placement.mov")
        let bytes = Data(repeating: 81, count: 4 * 1024 * 1024 + 19)
        try bytes.write(to: file)
        let socket = H3CockpitFieldAddress(node: "71", input: "source")
        let input = try f.project.retainTakeInput(
            file,
            role: "placement",
            slot: "Trimmed placement",
            sourceID: nil,
            socket: socket
        )
        var attempt = f.take
        attempt.inputs = [input]
        let wire = CockpitComfyTestProtocol.session(replies: [])
        defer { wire.invalidateAndCancel() }
        let rental = f.studio.compute.rental
        let renderer = try TakeRenderer(
            project: f.project,
            sceneID: f.scene,
            endpoint: #require(rental.readyURL),
            jobs: f.studio.compute.jobs,
            session: wire
        )
        let graph = try await renderer.stagedGraph(for: &attempt, rental: rental)
        let staged = "conceptstudio/\(input.digest).mov"
        #expect(attempt.inputs.first?.stagedName == staged && graph["71"]?.objectValue?["inputs"]?
            .objectValue?["source"] == .string(staged))
        let requests = await f.backend.requests.filter { $0.url?.path == "/take-input" }
        #expect(requests.map { $0.value(forHTTPHeaderField: "X-Input-Offset") } == ["0", "4194304"])
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "X-Take-ID") == attempt.id.uuidString &&
                $0.url?.host() == "exact123-8801.proxy.runpod.net" && $0
                .value(forHTTPHeaderField: "Authorization") != nil
        })
        #expect(requests.compactMap(\.httpBody).reduce(Data(), +) == bytes)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
    }

    @Test func productionFinishCancellationAndQueueRecoveryPreserveOriginalReceipts() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let wire = CockpitComfyTestProtocol.session(replies: [.init(f.registry)])
        defer { wire.invalidateAndCancel() }
        try await f.queue(f.quote, wire)
        let jobs = f.studio.compute.jobs
        try jobs.cancelWaiting(f.take.id)
        let removed = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(removed.execution.failure == "Removed from queue." && removed.execution.submittedAt == nil)
        var orphan = TakeRecord(
            takeID: UUID(),
            shotID: f.take.shotID,
            sceneRevision: 1,
            request: f.take.request,
            inputs: []
        )
        orphan.finish = f.take.finish
        _ = try f.project.publishNewTake(orphan, sceneID: f.scene)
        let recovered = try jobs.sceneFinishes(in: f.project, sceneID: f.scene)
        #expect(recovered.count == 2 && recovered.allSatisfy { $0.execution.state == .failed })
        #expect(jobs.records.count == 1)
        orphan.execution.submittedAt = Date()
        orphan.execution.state = .unknown
        try f.project.saveTake(orphan, sceneID: f.scene)
        #expect(try jobs.sceneFinishes(in: f.project, sceneID: f.scene).first { $0.id == orphan.id }?.execution
            .state == .unknown)
    }
}
