@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor struct ShotPageTests {
    @Test func stateComesFromTheQueueAndNeverChangesTheChoice() {
        func presentation(
            state: ComputeJob.State? = nil,
            planned: Bool = true,
            arrived: Bool = false,
            chosen: Bool = false,
            issues: [String] = []
        ) -> ShotPresentation {
            let jobs = state.map { [ComputeJob(kind: .render, origin: temporaryTestDirectory(), state: $0)] } ?? []
            return ShotPresentation(planned: planned, jobs: jobs, issues: issues, arrived: arrived, chosen: chosen)
        }
        #expect(presentation(planned: false).state == .empty)
        #expect(presentation().state == .planned)
        #expect(presentation(state: .waiting, chosen: true).state == .queued)
        var waiting = ComputeJob(kind: .render, origin: temporaryTestDirectory())
        waiting.request = .productionTake(sceneID: "scene", shotID: "shot")
        let queued = ShotPresentation(planned: true, jobs: [waiting], issues: [], arrived: false, chosen: false)
        #expect(queued.detail.contains(waiting.title) && waiting.title.contains(waiting.id.uuidString.prefix(8)))
        let startup = ShotPresentation(
            planned: true,
            jobs: [waiting],
            issues: [],
            startup: "Billing during startup.",
            arrived: false,
            chosen: false
        )
        #expect(startup.state == .preparing && startup.detail.contains("Billing"))
        #expect(presentation(state: .preparing).state == .preparing)
        #expect(presentation(state: .submitted).state == .preparing)
        #expect(presentation(state: .running, chosen: true).state == .rendering)
        #expect(presentation(arrived: true).state == .arrived)
        #expect(presentation(arrived: true, chosen: true).state == .chosen)
        #expect(presentation(issues: ["Missing cut"]).detail == "Missing cut")
        #expect(presentation(state: .unknown).state == .blocked)
        #expect(presentation(state: .retained).state == .blocked)
        #expect(presentation(state: .failed).state == .failed)
        #expect(presentation(state: .failed).detail.contains("spend unknown"))
    }

    @Test func liveProgressBelongsToTheAcknowledgedPromptAndLease() throws {
        var job = ComputeJob(kind: .render, origin: temporaryTestDirectory(), state: .submitted)
        job.podID = "original"
        let url = try #require(URL(string: "https://render.invalid"))
        #expect(ShotLivePrompt(job: job, podID: "original", server: url) == nil)
        job.remoteID = "reported-job"
        #expect(ShotLivePrompt(job: job, podID: "replacement", server: url) == nil)
        #expect(ShotLivePrompt(job: job, podID: "original", server: url)?.client == job.id)
        job.state = .done
        #expect(ShotLivePrompt(job: job, podID: "original", server: url) == nil)
    }

    @Test func coldQuoteDisclosesKnownHourlyRatesWithoutAssigningRenderTime() {
        let quote = ShotRenderEstimate.coldBasis(rates: [2, 3], requestedCap: 10)
        #expect(quote.contains(StudioMoney.format(2)) && quote.contains(StudioMoney.perHour(3)))
        #expect(quote.contains("Requested ceiling " + StudioMoney.format(10)))
        #expect(quote.contains("duration not measured"))
        #expect(!ShotRenderEstimate.coldBasis(rates: [], requestedCap: 10).contains("/hour"))
    }

    @Test(arguments: [false, true])
    func quoteUsesComparableRemoteIntervalsAndOmitsUnmeasuredTime(legacyLongTake: Bool) throws {
        let scene = PrevisScene.make(
            id: "scene",
            name: "Scene",
            takeID: "blocking",
            shotID: "shot",
            cameraMarkID: "mark"
        )
        var shot = try #require(scene.shots.first)
        if legacyLongTake { shot.frameCount = ShotPlan.frameCount(seconds: 15) }
        shot.prompt = ShotPrompt(text: "The door opens.", sceneRevision: scene.revision, writtenBy: "template")
        var plan = ShotPlan.suggested(for: shot)
        plan.branches = [.manualPrompts]
        for endpoint in ShotFrameEndpoint.allCases {
            plan.setSource(.none, for: endpoint)
        }
        let graph = try ShotPlan.graph(), id = UUID(), leaseStart = Date(timeIntervalSince1970: 100)
        var frozen = try plan.request(for: shot, id: id, seed: 7, inputs: [], graph: graph)
        if legacyLongTake {
            // This request was labeled Long take before automatic selection. Its submitted graph is identical.
            var saved = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(frozen)) as? [String: Any])
            saved["recipeID"] = "longTake"
            saved["recipeVersion"] = 1
            frozen = try JSONDecoder().decode(TakeRequest.self, from: JSONSerialization.data(withJSONObject: saved))
        }
        var take = TakeRecord(takeID: id, shotID: shot.id, sceneRevision: scene.revision, request: frozen, inputs: [])
        take.execution.podID = "render-pod"
        take.execution.state = .done
        func estimate(_ take: TakeRecord, _ plan: ShotPlan) -> ShotRenderEstimate? {
            ShotRenderEstimate.comparable(
                takes: [take],
                plan: plan,
                shot: shot,
                sceneRevision: scene.revision,
                podID: "render-pod",
                leaseStart: leaseStart,
                rate: 3,
                graph: graph
            )
        }
        #expect(estimate(take, plan) == nil)
        take.execution.remoteStartedAt = leaseStart.addingTimeInterval(600)
        take.execution.remoteFinishedAt = leaseStart.addingTimeInterval(720)
        take = try JSONDecoder().decode(TakeRecord.self, from: JSONEncoder().encode(take))
        let quote = try #require(estimate(take, plan))
        #expect(quote.seconds == 120 ... 120)
        #expect(quote.dollars.lowerBound == 0.10)
        plan.controls[ShotPlan.steps.fieldID] = .int(9)
        #expect(estimate(take, plan) == nil)
        plan.controls = [:]
        take.execution.podID = "different-pod"
        #expect(estimate(take, plan) == nil)
    }

    @Test func renderEstimateMatchesCompletedFreeformRefPackTake() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var actor = project.newAsset(name: "Violet", role: .character)
        actor.description = "Slight young woman with dark hair tipping silver."
        try project.storeAsset(actor)
        let built = try writeTestRefPackBuild(
            in: root, slug: actor.slug, name: actor.name, role: .character,
            buildID: "v1", description: actor.description, seedByte: 5
        )
        var scene = try project.createScene(named: "Courtyard")
        scene.shots[0].referenceAssetSlugs = [actor.slug]
        let shot = scene.shots[0]
        var plan = ShotPlan(
            writtenShot: "She walks across the wet cobblestones.",
            routes: [ShotRoute(slug: actor.slug, method: .refpack, buildID: built.buildDirectory.lastPathComponent)]
        )
        for endpoint in ShotFrameEndpoint.allCases {
            plan.setSource(.none, for: endpoint)
        }
        var take = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), adapterFolder: { _ in throw CancellationError() }
        )
        let leaseStart = Date(timeIntervalSince1970: 100)
        take.execution.podID = "render-pod"
        take.execution.state = .done
        take.execution.remoteStartedAt = leaseStart.addingTimeInterval(60)
        take.execution.remoteFinishedAt = leaseStart.addingTimeInterval(180)
        let context = try project.renderContext(scene: scene, shot: shot, plan: plan)
        let quote = try #require(ShotRenderEstimate.comparable(
            takes: [take], plan: plan.resolvingBlocking(for: shot, in: scene), shot: shot,
            sceneRevision: scene.revision, podID: "render-pod", leaseStart: leaseStart, rate: 3,
            graph: ShotPlan.graph(), referenceMap: context.references
        ))
        #expect(quote.seconds == 120 ... 120)
    }
}
