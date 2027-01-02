import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

private extension OperationFixture {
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

    func finish(_ source: TakeRecord, upscale: Bool, interpolate: Bool) async throws {
        let passes = try await project.freezeTakeFinishes(
            sceneID: scene, shotID: source.shotID, takeID: source.id, upscale: upscale, interpolate: interpolate
        )
        if !passes.isEmpty { try queue(passes) }
    }

    func run(_ job: TakeRecord, delivering name: String) async throws -> TakeRecord {
        let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/" + name)
        let wire = try CockpitComfyTestProtocol.session(replies: [
            .init("""
            {"test-finish":{"status":{"completed":true},"outputs":{"71":{"files":[
                {"filename":"\(name)","subfolder":"","type":"output"}]}}}}
            """),
            .init(status: 200, headers: ["Content-Type": "video/quicktime"], body: Data(contentsOf: fixture)),
        ])
        defer { wire.invalidateAndCancel() }
        // The job that depends on the previous delivery gets its movie here.
        var resolved = job
        try project.resolveFinishInput(&resolved, sceneID: scene)
        try project.saveTake(resolved, sceneID: scene)
        try send(resolved, as: "test-finish")
        try await renderer(wire).resume(resolved)
        let result = try project.finish(sceneID: scene, id: job.id)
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
    func wholeTakeFinishesMatchEditsJobsWithTheRequestedInputs(upscale: Bool, interpolate: Bool) async throws {
        let f = try await OperationFixture()
        defer { f.clean() }
        let source = try await f.chooseSource()
        let settings: [SceneFinish.Settings] = (upscale ? [.upscale] : []) + (interpolate ? [.interpolate] : [])
        let scene = try #require(f.project.scenes.first)
        let trimmed = try f.addPlacement(.interpolate, trim: 1 ..< 3)
        try await f.finish(source, upscale: upscale, interpolate: interpolate)
        let jobs = try f.studio.compute.jobs.records.map { try f.project.finish(sceneID: f.scene, id: $0.id) }
        #expect(jobs.compactMap { $0.finish?.settings } == settings)
        try #require(jobs.count == settings.count)
        if jobs.isEmpty {
            #expect(try f.project.takeFinishes(sceneID: f.scene, shotID: source.shotID).isEmpty)
            return
        }
        if jobs.count == 2 {
            #expect(f.studio.compute.jobs.records.map(\.state) == [.waiting, .planned])
            var dependent = jobs[1]
            #expect(throws: StudioError.self) { try f.project.resolveFinishInput(&dependent, sceneID: f.scene) }
        }

        var input = try #require(source.completedMovie)
        for (job, setting) in zip(jobs, settings) {
            #expect(f.studio.compute.jobs.records.first { $0.id == job.id }?.state == .waiting)
            let edit = try f.addPlacement(setting)
            let placementID = try #require(edit.placements.last?.placementID)
            let reference = try await f.project.freezeFinish(scene: scene, edit: edit, placementID: placementID)
            let socket = try #require(reference.inputs.first?.socket)
            let file = setting == .upscale ? "take-2x.mov" : upscale ? "take-2x-48fps.mov" : "finished-1-5-48fps.mov"
            let result = try await f.run(job, delivering: file)
            #expect(result.request.fps == reference.request.fps)
            #expect(result.request.expectedFrameCount == reference.request.expectedFrameCount)
            #expect(result.request.requestedSeconds == reference.request.requestedSeconds)
            #expect(result.finish?.trim == 0 ..< 4)
            let sent = try #require(result.inputs.first)
            let root = f.project.directory
            #expect(result.inputs.count == 1 && sent.digest == input.digest)
            #expect(try Data(contentsOf: root.appendingPathComponent(sent.retainedPath))
                == Data(contentsOf: root.appendingPathComponent(input.relativePath)))
            var expected = H3CockpitGraph.Draft(reference.request.graph)
            expected.set(socket, .string((sent.retainedPath as NSString).lastPathComponent))
            #expect(result.request.graph == expected.nodes)
            input = try #require(result.completedMovie)
        }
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
        try await f.finish(original, upscale: true, interpolate: true)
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
        // Any delivered take can be finished. This one is never source.
        let source = try await ProductionMovieFixture.deliver(
            in: f.project, sceneID: f.scene, shotID: f.take.shotID, frames: 4
        )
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
            sceneID: f.scene, shotID: source.shotID, takeID: source.id, upscale: true, interpolate: true
        )
        let submit: @MainActor () async throws -> Void = {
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
            try await wire.stopDuringDelivery(session, submit: submit)
        } else { try await submit() }
        #expect(await wire.submissions.count == (stopping ? 1 : 2))
        #expect(jobs.records.allSatisfy { $0.state == .done })
        let reopened = try ProductionProject.open(at: f.project.directory)
        let results = try reopened.takeFinishes(sceneID: f.scene, shotID: source.shotID)
        #expect(source.finishedRecord(in: results)?.id == passes[stopping ? 0 : 1].id)
    }
}
