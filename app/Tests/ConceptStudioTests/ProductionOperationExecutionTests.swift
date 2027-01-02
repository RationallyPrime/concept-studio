import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// A finish an earlier version of the app queued on a rented GPU. Comfy is a local script.
@MainActor
struct OperationFixture {
    let project: ProductionProject
    let scene: String
    let studio: StudioSession
    let take: TakeRecord
    let quote = ProductionOperationQuote(podID: "exact123", lease: UUID(), hourlyRate: 2, budget: 5)
    let endpoint = URL(string: "https://exact123-8188.proxy.runpod.net")!

    init() async throws {
        var made = try ProductionProject.create(at: temporaryTestDirectory("production-operation"))
        let scene = try made.createScene(named: "Finish")
        let shot = try #require(scene.shots.first)
        project = made
        self.scene = scene.id
        let (prefs, _) = try temporaryPreferences()
        studio = makeTestSession(preferences: prefs)
        studio.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        studio.compute.jobs.resolveBookmark = { _ in made.directory }
        studio.compute.jobs.permitsDispatch = { id, external in id == "exact123" && external == nil }
        studio.compute.jobs.ready = {}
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

    func queue(_ takes: [TakeRecord]) throws {
        let priced = takes.map { take in
            var take = take
            take.cost.operationQuote = quote
            take.cost.quoteBasis = quote.description
            return take
        }
        try studio.compute.jobs.enqueueTakes(priced, sceneID: scene, in: project, budget: quote.budget)
    }

    /// The pod accepted the queued job as `promptID`.
    func send(_ job: TakeRecord, as promptID: String) throws {
        let jobs = studio.compute.jobs
        try jobs.dispatch(job.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        try jobs.recordSubmission(of: job, as: promptID, at: endpoint, in: project, sceneID: scene)
    }

    func renderer(_ wire: URLSession) throws -> TakeRenderer {
        try TakeRenderer(
            project: project, sceneID: scene, endpoint: endpoint, jobs: studio.compute.jobs, session: wire
        )
    }

    func clean() {
        try? FileManager.default.removeItem(at: project.directory)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionFinishKeepsItsReceiptUntilTheTrimmedOutputIsRecorded() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        try f.queue([f.take])
        let jobs = f.studio.compute.jobs
        let queued = try #require(jobs.records.first)
        #expect(queued.operationTitle == f.take.finish?.title)
        #expect(queued.request == .productionFinish(sceneID: f.scene, shotID: f.take.shotID))
        #expect(queued.budget == f.quote.budget && queued.ceiling == f.quote.budget)
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.take.shotID).isEmpty)
        try f.send(f.take, as: "finish1")
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init("""
            {"finish1":{"status":{"completed":true},"outputs":{"71":{"files":[
            {"filename":"upscaled.mov","subfolder":"production","type":"output"}]}}}}
            """), .init(failure: .networkConnectionLost),
        ])
        defer { wire.invalidateAndCancel() }
        await #expect(throws: StudioError.self) { try await f.renderer(wire).resume(f.take) }
        let interrupted = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(interrupted.execution.submittedAt != nil && interrupted.execution.promptID == "finish1")
        #expect(interrupted.cost.operationQuote == f.quote)
        #expect(jobs.records.first?.state == .collecting && interrupted.outputs.isEmpty)
        let movie = f.project.directory.appendingPathComponent("delivered.mov")
        try ProductionMovieFixture.copyNumbered(first: 8, frames: 4, to: movie)
        let recovery = try CockpitComfyTestProtocol.session(replies: [
            .init(status: 200, headers: ["Content-Type": "video/quicktime"], body: Data(contentsOf: movie)),
        ])
        defer { recovery.invalidateAndCancel() }
        let resumed = try f.renderer(recovery)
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
        let jobs = f.studio.compute.jobs
        let wire = CockpitComfyTestProtocol.session(replies: [.init(#"{"p":{"status":{"completed":false}}}"#)])
        defer { wire.invalidateAndCancel() }
        try f.queue([f.take])
        try f.send(f.take, as: "p")
        let renderer = try f.renderer(wire)
        let task = Task { try await renderer.resume(f.take) }
        defer { task.cancel() }
        try #require(await eventually(within: 3) {
            CockpitComfyTestProtocol.script.withLock { $0.requests.last?.url?.path == "/history/p" }
        })
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        let awaiting = try f.project.finish(sceneID: f.scene, id: f.take.id)
        #expect(awaiting.execution.promptID == "p" && awaiting.execution.submittedAt != nil)
        #expect(jobs.records.first?.state == .submitted && awaiting.outputs.isEmpty)
    }

    @Test func productionFinishCancellationAndQueueRecoveryPreserveOriginalReceipts() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        try f.queue([f.take])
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
