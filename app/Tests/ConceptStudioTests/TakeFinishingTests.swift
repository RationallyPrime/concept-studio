import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

private extension OperationFixture {
    var finishingRegistry: String {
        """
        {"RTXVideoSuperResolution":{},"FrameInterpolate":{},"FrameInterpolationModelLoader":{},
         "StudioUpscalePlacement":{"input":{"required":{"source":["STRING"],"scale":[[2]]}}},
         "StudioInterpolatePlacement":{"input":{"required":{"source":["STRING"],"multiplier":[[2]],
            "model_name":[["rife_v4.26_heavy.safetensors"]]}}}}
        """
    }

    func chooseSource() async throws -> TakeRecord {
        let original = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene, shotID: take.shotID, frames: 4
        )
        let choice = try await project.prepareChoice(sceneID: scene, shotID: take.shotID, takeID: original.id)
        try project.commitChoice(choice)
        return original
    }

    func addPlacement(_ setting: SceneFinish.Settings, trim: Range<Int>? = nil) throws -> SceneEdit {
        let saved = try project.edit(for: scene)
        var edit = saved
        let id = edit.append(shotID: take.shotID)
        edit.placements[edit.placements.count - 1].finishSettings = setting
        if let trim { try edit.trim(id, first: trim.lowerBound, last: trim.upperBound - 1, frameCount: 4) }
        try project.saveEdit(edit, replacing: saved, for: scene)
        return edit
    }

    func finish(_ source: TakeRecord, upscale: Bool, interpolate: Bool, wire: URLSession) async throws {
        try await studio.queueTakeFinishes(
            sceneID: scene, shotID: source.shotID, takeID: source.id, in: project,
            upscale: upscale, interpolate: interpolate, quote: quote, transport: wire
        )
    }

    func run(_ job: TakeRecord, delivering name: String, through wire: URLSession) async throws -> TakeRecord {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/" + name)
        let replies: [CockpitComfyTestProtocol.Reply] = try [
            .init(finishingRegistry), .init(#"{"prompt_id":"test-finish"}"#),
            .init("""
            {"test-finish":{"status":{"completed":true},"outputs":{"71":{"files":[
                {"filename":"\(name)","subfolder":"","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/quicktime"], body: Data(contentsOf: fixture)),
        ]
        CockpitComfyTestProtocol.script.withLock { $0.replies = replies }
        let jobs = studio.compute.jobs
        try jobs.dispatch(job.id, podID: quote.podID, ceiling: quote.budget, spend: 0)
        // Reopen for each dispatch, including the job that depends on the previous delivery.
        let reopened = try ProductionProject.open(at: project.directory)
        let renderer = try TakeRenderer(
            project: reopened, sceneID: scene, endpoint: #require(studio.compute.rental.readyURL), jobs: jobs,
            session: wire
        )
        try await renderer.submit(job, rental: studio.compute.rental, approve: {})
        let result = try reopened.finish(sceneID: scene, id: job.id)
        try #require(result.completedMovie != nil)
        return result
    }

    /// Placement 0 plays source frames 1 and 2 and asks for smooth motion. `finished` is the whole take's finish.
    func checkCut(
        in project: ProductionProject, edit saved: SceneEdit, original: TakeRecord, finished: TakeOutput,
        settings: [SceneFinish.Settings]
    ) async throws -> SceneCut.Placement {
        let scene = try #require(project.scenes.first { $0.id == self.scene })
        let smooth = settings.contains(.interpolate)
        let cut = try await project.resolveCut(scene: scene, edit: saved)
        let item = try #require(cut.placements.first)
        #expect(item.inFrame == 1 && item.outFrameExclusive == 3)
        // The cut plays the finished take, trimmed to the same moments.
        #expect(item.url?.path == project.directory.appendingPathComponent(finished.relativePath).path)
        let frames = try await MediaEditor.videoTimeline(url: #require(item.url)).times
        let step = smooth ? 2 : 1
        #expect(item.range.start == frames[step] && item.range.end == frames[3 * step])
        #expect(item.duration == TakeReviewTiming.shotTime(2))
        #expect(cut.frameDuration == CMTime(value: 1, timescale: smooth ? 48 : 24))
        // This placement asked for smooth motion. An enlarged take alone does not give it that.
        #expect((item.missingFinish == nil) == smooth)
        let report = project.deliveryProvenance(scene: scene, edit: saved, cut: cut)
        #expect(report.placements.first?.finishOperations == settings.map(\.title))
        #expect(report.placements.first?.outputDigest == finished.digest)

        var originalOnly = saved
        originalOnly.placements[0].finishOverride = .source
        let unfinished = try await project.resolveCut(scene: scene, edit: originalOnly).placements.first
        #expect(unfinished?.missingFinish == nil && unfinished?.url?.path == original.completedMovie
            .map { project.directory.appendingPathComponent($0.relativePath).path })

        // A damaged finish falls back to the take and says so.
        let file = project.directory.appendingPathComponent(finished.relativePath)
        let bytes = try Data(contentsOf: file)
        try Data("damaged".utf8).write(to: file)
        let fallback = try await project.resolveCut(scene: scene, edit: saved).placements.first
        #expect(fallback?.url == unfinished?.url && fallback?.missingFinish != nil)
        try bytes.write(to: file)
        return item
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: [false, true], [false, true])
    func wholeTakeFinishesSendEditsJobsWithTheRequestedInputs(upscale: Bool, interpolate: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let source = try await f.chooseSource()
        let settings: [SceneFinish.Settings] = (upscale ? [.upscale] : []) + (interpolate ? [.interpolate] : [])
        let wire = CockpitComfyTestProtocol.session(replies: Array(
            repeating: .init(f.finishingRegistry),
            count: settings.count
        ))
        defer { wire.invalidateAndCancel() }
        let scene = try #require(f.project.scenes.first)
        let trimmed = try f.addPlacement(.interpolate, trim: 1 ..< 3)
        try await f.finish(source, upscale: upscale, interpolate: interpolate, wire: wire)
        let jobs = try f.studio.compute.jobs.records.map { try f.project.finish(sceneID: f.scene, id: $0.id) }
        #expect(jobs.compactMap { $0.finish?.settings } == settings)
        try #require(jobs.count == settings.count)
        if jobs.isEmpty {
            #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
            #expect(try f.project.takeFinishes(sceneID: f.scene, shotID: source.shotID).isEmpty)
            return
        }
        if jobs.count == 2 {
            #expect(f.studio.compute.jobs.records.map(\.state) == [.waiting, .planned])
            var dependent = jobs[1]
            #expect(throws: StudioError.self) { try f.project.resolveFinishInput(&dependent, sceneID: f.scene) }
        }

        var input = try #require(source.completedMovie)
        var expectedBodies: [Data] = []
        for (job, setting) in zip(jobs, settings) {
            #expect(f.studio.compute.jobs.records.first { $0.id == job.id }?.state == .waiting)
            let edit = try f.addPlacement(setting)
            let placementID = try #require(edit.placements.last?.placementID)
            let reference = try await f.project.freezeFinish(scene: scene, edit: edit, placementID: placementID)
            let socket = try #require(reference.inputs.first?.socket)
            var expected = try reference.request.draft(forGPU: nil)
            expected.set(socket, .string("conceptstudio/\(input.digest).mov"))
            expectedBodies.append(CockpitComfyClient.body(graph: expected.nodes, clientID: job.id))
            let file = setting == .upscale ? "take-2x.mov" : upscale ? "take-2x-48fps.mov" : "finished-1-5-48fps.mov"
            let result = try await f.run(job, delivering: file, through: wire)
            #expect(result.request.fps == reference.request.fps)
            #expect(result.request.expectedFrameCount == reference.request.expectedFrameCount)
            #expect(result.request.requestedSeconds == reference.request.requestedSeconds)
            #expect(result.finish?.trim == 0 ..< 4)
            let uploaded = await f.backend.requests
                .filter { $0.value(forHTTPHeaderField: "X-Take-ID") == job.id.uuidString }
            #expect(try uploaded
                .compactMap(\.httpBody) ==
                [Data(contentsOf: f.project.directory.appendingPathComponent(input.relativePath))])
            input = try #require(result.completedMovie)
        }
        let submitted = CockpitComfyTestProtocol.script.withLock { $0.requests.filter { $0.url?.path == "/prompt" } }
        let decoder = JSONDecoder()
        #expect(try submitted.compactMap(\.httpBody).map { try decoder.decode(JSONValue.self, from: $0) } ==
            expectedBodies.map { try decoder.decode(JSONValue.self, from: $0) })
        let reopened = try ProductionProject.open(at: f.project.directory)
        let takes = try reopened.takes(sceneID: f.scene, shotID: source.shotID)
        #expect(takes.map(\.id) == [source.id])
        let original = try #require(takes.first)
        let finishes = try reopened.takeFinishes(sceneID: f.scene, shotID: source.shotID)
        #expect(original.finishedMovie(in: finishes)?.relativePath == input.relativePath)
        #expect(original.completedMovie?.relativePath == source.completedMovie?.relativePath)
        #expect(try await TakeMedia.measure(reopened.directory.appendingPathComponent(input.relativePath)) == input
            .media)
        // A second take with identical movie bytes does not inherit the first take's finish.
        let other = try await ProductionMovieFixture.deliver(
            in: reopened,
            sceneID: f.scene,
            shotID: source.shotID,
            frames: 4
        )
        #expect(other.finishedMovie(in: finishes) == nil)
        #expect(try reopened.finishes(sceneID: f.scene).isEmpty)
        let saved = try reopened.edit(for: f.scene)
        #expect(saved.placements.first == trimmed.placements.first)
        let item = try await f.checkCut(
            in: reopened, edit: saved, original: original, finished: input, settings: settings
        )
        let placement = try await reopened.freezeFinish(scene: scene, edit: saved, placementID: item.id)
        #expect(placement.request.expectedFrameCount == 4 && placement.finish?.trim == 1 ..< 3)
    }

    @Test func removingQueuedUpscaleCancelsInterpolationAndReleasesTheQueue() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let original = try await f.chooseSource()
        let wire = CockpitComfyTestProtocol.session(replies: [.init(f.finishingRegistry), .init(f.finishingRegistry)])
        defer { wire.invalidateAndCancel() }
        try await f.finish(original, upscale: true, interpolate: true, wire: wire)
        let jobs = f.studio.compute.jobs
        try #require(jobs.records.map(\.state) == [.waiting, .planned])
        let upscale = jobs.records[0].id
        let interpolate = jobs.records[1].id
        let unrelated = try jobs.enqueue(jobs.planTraining(in: f.project.directory), in: f.project.directory)
        try jobs.cancelWaiting(upscale)

        let saved = try JSONDecoder().decode(ComputeRecords.self, from: Data(contentsOf: f.studio.compute.store.url))
        #expect(saved.jobs.map(\.state) == [.failed, .failed, .waiting])
        let reopened = try ProductionProject.open(at: f.project.directory)
        let finishes = try reopened.takeFinishes(sceneID: f.scene, shotID: original.shotID)
        let dependent = try #require(finishes.first { $0.id == interpolate })
        #expect(dependent.execution.state == .failed && dependent.execution.failure != nil)
        #expect(dependent.execution.submittedAt == nil && dependent.completedMovie == nil)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.allSatisfy { $0.httpMethod == "GET" } })
        #expect(await f.backend.requests.allSatisfy { $0.url?.path != "/take-input" })
        try jobs.dispatch(unrelated.id, podID: f.quote.podID, ceiling: f.quote.budget, spend: 0)
        #expect(jobs.records.last?.state == .preparing)
    }

    @Test func serverlessFinishReviewsBothPassesBeforeItStarts() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let original = try await f.chooseSource()
        let passes = try await f.project.freezeTakeFinishes(
            sceneID: f.scene, shotID: original.shotID, takeID: original.id, upscale: true, interpolate: false
        )
        let first = try #require(passes.first)
        let single = try await ServerlessPostSheet.followUp(
            for: first, smoothAfterUpscale: false, project: f.project, sceneID: f.scene
        ) {
            Issue.record("A single finish should not request storage for a second movie.")
            return nil
        }
        #expect(single.second == nil && single.owner == nil)
        let pair = try await ServerlessPostSheet.followUp(
            for: first, smoothAfterUpscale: true, project: f.project, sceneID: f.scene
        ) { "artist" }
        let next = try #require(pair.second)
        #expect(pair.owner == "artist")
        #expect(next.finish?.upstreamFinishID == first.id)
        #expect(next.finish?.settings == .interpolate)
        #expect(next.inputs.isEmpty)
        await #expect(throws: StudioError.self) {
            try await ServerlessPostSheet.followUp(
                for: first, smoothAfterUpscale: true, project: f.project, sceneID: f.scene
            ) { nil }
        }
        #expect(f.studio.compute.jobs.records.isEmpty)
    }

    @Test(arguments: [false, true])
    func serverlessFinishDeliversBothOrStopsWithTheVerifiedUpscale(stopping: Bool) async throws {
        let f = try await OperationFixture()
        let preferences = IsolatedDefaults()
        defer { f.clean(); preferences.remove() }
        let chosen = try await f.chooseSource()
        let directory = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production")
        let pages = try ["take-2x.mov", "take-2x-48fps.mov"].map { name in
            try RunPodServerlessTests().movieStream(
                Data(contentsOf: directory.appendingPathComponent(name)),
                name: name
            )
        }
        let wire = FittingQueueWire(movies: pages, route: .fl2va)
        let session = FittingExamTests.openQueue(project: f.project.directory, preferences: preferences, backend: wire)
        session.production = f.project
        let jobs = session.compute.jobs
        let price = ServerlessPost.Price(
            hourlyRate: 2.5, seconds: H3VideoVariant.timeout, account: session.gpu.runpodKeyFingerprint
        )
        let passes = try await f.project.freezeTakeFinishes(
            sceneID: f.scene, shotID: chosen.shotID, takeID: chosen.id, upscale: true, interpolate: true
        )
        let movie = AsyncGate(), reply = AsyncGate()
        if stopping { await wire.setFault(.cancelDuringDelivery(movie, reply)) }
        let send = Task { @MainActor in
            for var take in passes {
                try f.project.resolveFinishInput(&take, sceneID: f.scene)
                let plan = try await ServerlessPost(take: take, project: f.project) { nil }
                try await session.submitHubRender(
                    take, project: f.project, sceneID: f.scene, repositories: "", token: "read",
                    hubTransport: wire, post: .init(plan: plan, price: price)
                )
            }
        }
        if stopping {
            let ready = await eventually { jobs.records.first?.canRequestHubStop == true }
            if !ready { await movie.open() }
            try #require(ready)
            let stop = Task { try await session.requestHubStop(passes[0].id) }
            await #expect(throws: CancellationError.self) { try await send.value }
            await reply.open()
            _ = try? await stop.value
        } else { try await send.value }
        #expect(await wire.submissions.count == (stopping ? 1 : 2))
        #expect(jobs.records.allSatisfy { $0.state == .done })
        let reopened = try ProductionProject.open(at: f.project.directory)
        let results = try reopened.takeFinishes(sceneID: f.scene, shotID: chosen.shotID)
        #expect(chosen.finishedRecord(in: results)?.id == passes[stopping ? 0 : 1].id)
    }

    @Test func readOnlyChosenTakeSendsNoFinishingRequests() async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let original = try await f.chooseSource()
        let directory = f.project.directory
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: directory.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path) }
        f.studio.production = try ProductionProject.open(at: directory)
        f.studio.openScene(f.scene)
        try #require(f.studio.sceneShots?.isReadOnly == true)
        let wire = CockpitComfyTestProtocol.session(replies: [])
        defer { wire.invalidateAndCancel() }
        await #expect(throws: StudioError.self) {
            try await f.finish(original, upscale: true, interpolate: true, wire: wire)
        }
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
        #expect(f.studio.compute.jobs.records.isEmpty)
        #expect(try f.project.takeFinishes(sceneID: f.scene, shotID: original.shotID).isEmpty)
    }
}
