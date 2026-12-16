import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct StockSamplingTests {
    @Test func savedShotFailsBeforeWritingPromptsAndCanBeCorrected() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Train")
        let shot = scene.shots[0]
        var plan = ShotPlan(writtenShot: "The train departs.")
        plan.controls["49.preset"] = .string("Custom")
        plan.controls["49.preset.sampler"] = .string("res_2s")
        plan.controls["49.preset.scheduler"] = .string("beta57")
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        var saved = try project.plan(sceneID: scene.id, shot: shot)
        do {
            _ = try await project.freezeTake(
                scene: scene, shot: shot, plan: saved, catalog: .bundled(),
                writePrompts: { _ in Issue.record("Called the prompt writer"); return [] },
                adapterFolder: { _ in throw CancellationError() }
            )
            Issue.record("Froze a shot with unsupported sampling")
        } catch {
            for word in ["res_2s", "beta57", "RES4LYF", "Speed settings"] {
                #expect(error.localizedDescription.contains(word))
            }
        }
        saved.controls["49.preset.sampler"] = .string("heun")
        saved.controls["49.preset.scheduler"] = .string("beta")
        // Generation discards these stale refinement overrides.
        saved.controls["49.preset.refine_scheduler"] = .string("beta57")
        let take = try await project.freezeTake(
            scene: scene, shot: shot, plan: saved, catalog: .bundled(),
            adapterFolder: { _ in throw CancellationError() }
        )
        #expect(take.request.controls["49.preset.sampler"] == .string("heun"))
        #expect(take.request.controls["49.preset.scheduler"] == .string("beta"))
        try ComputeJobTests.withGrants().enqueueTakes([take], sceneID: scene.id, in: project, budget: 1)
    }

    @Test func replayAndRestoredTakeStopBeforeAQuoteOrHubAccess() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Train")
        let shot = scene.shots[0]
        let graph = try H3CockpitGraph.bundled()
        let nodes = try graph.prompt(for: graph.defaults, overrides: [ShotPlan.sampler: .string("res_2s")])
        let original = TakeRecord(
            takeID: UUID(), shotID: shot.id, sceneRevision: scene.revision,
            request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: shot.frameCount, graph: nodes),
            inputs: []
        )
        let replay = try project.replay(original)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let jobs = session.compute.jobs
        do {
            try jobs.enqueueTakes([replay], sceneID: scene.id, in: project, budget: 1)
            Issue.record("Accepted the replay")
        } catch { #expect(error.localizedDescription.contains("RES4LYF")) }
        do {
            try await session.submitHubRender(replay, project: project, sceneID: scene.id, repositories: "", token: "")
            Issue.record("Accepted the serverless take")
        } catch { #expect(error.localizedDescription.contains("RES4LYF")) }
        #expect(jobs.records.isEmpty)
        _ = try project.publishNewTake(original, sceneID: scene.id)
        var job = ComputeJob(id: original.id, kind: .render, origin: root)
        job.bookmark = Data()
        job.request = .productionTake(sceneID: scene.id, shotID: shot.id)
        jobs.resolveBookmark = { _ in root }
        jobs.restore([job])
        session.runWaitingComputeJob(job)
        await session.task?.value
        #expect(session.errorMessage?.contains("RES4LYF") == true)
        #expect(!session.showRenderQuote)
        #expect(jobs.records == [job])
    }

    @Test func cockpitPreservesExternalChoicesButRejectsManagedRentalAndSavedJob() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let run = H3CockpitRun(
            project: root,
            preferences: preferences.defaults,
            graphURL: root.appending(path: "absent")
        )
        let jobs = ComputeJobTests.withGrants()
        run.computeJobs = jobs
        try run.setValue(.string("beta57"), for: #require(run.field("49.preset.refine_scheduler")))
        #expect(throws: StudioError.self) { try run.queueRender() }
        #expect(jobs.records.isEmpty)
        run.server = "https://custom.invalid"
        try run.queueRender()
        var job = try #require(jobs.records.first)
        guard case let .render(data, stage, url, _) = job.request else {
            Issue.record("Missing Cockpit graph")
            return
        }
        #expect(url?.absoluteString == run.server)
        let node = try JSONValue(parsing: data).objectValue?["49"]?.objectValue
        #expect(node?["inputs"]?.objectValue?["preset.refine_scheduler"] == .string("beta57"))
        job.request = .render(graph: data, stage: stage, external: nil)
        jobs.restore([job])
        run.server = ""
        run.restoreBuiltIn()
        #expect(throws: StudioError.self) { try run.queueRender() }
        #expect(jobs.records == [job])
    }
}

extension StockSamplingTests {
    @Test func speedFitFollowsTheFrozenWeightAndLastPackWithoutChangingTheShot() throws {
        let graph = try ShotPlan.graph()
        var plan = ShotPlan()
        let adapter = ShotRoute(slug: "nora", method: .adapter, checkpoint: "cast.safetensors")
        plan.routes = [adapter]
        for (name, wantsReferences) in [("Turbo 8-step", false), ("Pika Flex 6-step", true)] {
            plan.controls["49.preset"] = .string(name)
            let emitted = try graph.prompt(
                for: graph.defaults,
                stage: .generateOnly,
                overrides: plan.generationOverrides
            )
            let file = try #require(H3CockpitGraph.Draft(emitted).input("49", "preset.lora")?.stringValue)
            #expect((plan.speedAdvice(in: graph) != nil) == wantsReferences)
            plan.routes += [ShotRoute(slug: "room"), ShotRoute(slug: "cup")]
            #expect((plan.speedAdvice(in: graph) != nil) == !wantsReferences)
            plan.routes.removeLast()
            #expect((plan.speedAdvice(in: graph) != nil) == !wantsReferences)
            plan.routes.removeLast()
            #expect((plan.speedAdvice(in: graph) != nil) == wantsReferences)
            plan.controls["49.preset"] = .string("Custom")
            plan.controls["49.preset.lora"] = .string(file)
            #expect((plan.speedAdvice(in: graph) != nil) == wantsReferences)
            plan.controls.removeValue(forKey: "49.preset.lora")
        }
        plan.controls["49.preset.lora"] = .string("unverified/pika_ref2va.safetensors")
        #expect(plan.speedAdvice(in: graph)?.contains("Unknown") == true)
        plan.controls["49.preset"] = .string("Full 30-step")
        #expect(plan.speedAdvice(in: graph) == nil)
        #expect(plan.routes == [adapter])
    }
}
