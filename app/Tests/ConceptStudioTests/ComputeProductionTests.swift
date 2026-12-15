import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ComputeProductionTests {
    private let production = PodTemplates.Production(
        templateID: "accepted-fixture",
        image: "ghcr.io/rationallyprime/concept-captioner-pod-production:test@sha256:" + String(
            repeating: "a",
            count: 64
        ),
        gpuID: "test"
    )

    @Test func combinedTemplateRequiresTheAcceptedH3Configuration() throws {
        let (preferences, _) = try temporaryPreferences()
        let gpu = makeWorkspace(UnreachableAgentTransport(), preferences)
        gpu.chooseTrainingModel(GPUWorkspace.h3BaseModel)
        gpu.offers = [.init(gpuID: "test", name: "Fixture GPU", memory: 96, price: 1, maxCount: 2)]
        gpu.selectedGPU = gpu.offers[0].id
        #expect(try gpu.podTemplateID == PodTemplates.id(trainer: "aitoolkit", captioning: false))
        gpu.productionTemplate = production
        #expect(try gpu.podTemplateID == production.templateID)
        gpu.gpuCount = 2
        #expect(try gpu.podTemplateID != production.templateID)
        gpu.gpuCount = 1
        gpu.rentsCaptionServer = true
        #expect(try gpu.podTemplateID == PodTemplates.id(trainer: "aitoolkit", captioning: true))
        gpu.rentsCaptionServer = false
        gpu.trainer = "musubi"
        #expect(try gpu.podTemplateID != production.templateID)
    }

    @Test func aPartialPreparationChargeCannotBecomeTheFinalPriceAfterLossOfContact() throws {
        let jobs = ComputeJobTests.withGrants()
        let folder = temporaryTestDirectory("unmeasured-render")
        let job = try jobs.enqueue(ComputeJob(kind: .render, origin: folder), in: folder)
        try jobs.dispatch(job.id, podID: "fixture", ceiling: 2, spend: 1)
        try jobs.update(job.id, state: .submitted, spend: 1.25)
        #expect(jobs.records.first?.cost == 0.25)
        try jobs.update(job.id, state: .done, detail: "Collected after reconnecting.")
        #expect(jobs.records.first?.cost == nil)
    }

    @Test(arguments: [true, false])
    func renderTransitionKeepsOneLeaseAndTheCollectedWeights(failStart: Bool) async throws {
        let (prefs, _) = try temporaryPreferences()
        let weights = Data("collected checkpoint".utf8)
        let downloader = FakeDownloader(["final.safetensors": weights])
        let (gpu, provider, watchdog) = try await rentWatchdogPod(
            .secure, watchdogPodKey: true, preferences: prefs, downloader: downloader
        )
        let origin = temporaryTestDirectory("production-transition")
        defer { try? FileManager.default.removeItem(at: origin) }
        try FileManager.default.createDirectory(at: origin, withIntermediateDirectories: true)
        // The rented pod is recorded in the current ledger shape; the workspace's own preference key is not read.
        let ledger = origin.appendingPathComponent("compute.json")
        let store = try ComputeStore(preferences: temporaryPreferences().0, url: ledger)
        try store.update { $0.training = gpu.saved }
        let compute = ComputeService(
            gpu: gpu,
            rental: CockpitPodRental(preferences: prefs, credentials: { "fixture" }, transport: watchdog),
            store: store
        )
        gpu.productionTemplate = production
        gpu.saved?.templateID = production.templateID
        let pod = RentedPod(
            id: "test",
            status: "RUNNING",
            cost: 1,
            gpu: .init(count: 1, id: production.gpuID),
            cloud: "SECURE",
            image: production.image
        )
        gpu.pod = pod
        gpu.saved?.pod = pod
        gpu.recordVerifiedProviderPod(pod, keyFingerprint: gpu.runpodKeyFingerprint)
        gpu.reconciledAccount = gpu.runpodKeyFingerprint
        let wire = ProductionAgentTransport(watchdog: watchdog, failStart: failStart)
        let agent = try PodAgentClient(
            baseURL: #require(URL(string: "https://test-8800.proxy.runpod.net")),
            token: "stub",
            transport: wire,
            downloader: downloader
        )
        gpu.agent = agent
        gpu.serviceInventory = try await agent.services()
        try verifyStoredOperationQuote(compute, in: origin)
        let first = ComputeJob(kind: .training, origin: origin, state: .done)
        compute.jobs.restore([first])
        compute.jobs.makeBookmark = { _ in Data([1]) }
        compute.jobs.resolveBookmark = { _ in origin }
        let next = try compute.jobs.enqueue(ComputeJob(kind: .render, origin: origin), in: origin)
        let run = H3CockpitRun(project: origin, preferences: prefs)
        run.computeJobs = compute.jobs
        run.managedRental = compute.rental
        let lease = try #require(compute.rental.renderLease)
        #expect(lease.id == pod.id && lease.spent == 0 && lease.rate == 1)
        try await declineFirstRenderNotice(run: run, job: next, lease: lease, compute: compute, wire: wire)
        try run.admitRender(next.id, at: lease.endpoint, totalCeiling: 1)
        if failStart {
            await #expect(throws: StudioError.self) { try await compute.prepareCombinedRender(
                jobID: next.id,
                podID: pod.id
            ) }
        } else {
            try await compute.prepareCombinedRender(jobID: next.id, podID: pod.id)
            try await compute.approveCombinedRender(jobID: next.id, podID: pod.id)
        }
        await gpu.watchdogSyncTask?.value
        #expect(compute.jobs.records.first == first)
        #expect(compute.jobs.records.last?.state == (failStart ? .waiting : .preparing))
        #expect(compute.jobs.records.last?.ceiling == 1)
        #expect(compute.jobs.records.last?.baseline == 0)
        #expect(gpu.watchdogStatus?.armed == true && gpu.watchdogStatus?.runStopAtUSD == 1)
        #expect(gpu.watchdogStatus?.rentalBudgetUSD == 10 && gpu.watchdogStatus?.runBudgetID == next.id.uuidString)
        #expect(await watchdog.watchdogDeleteCalls == 0)
        #expect(await wire.transitions == ["stop vllm", "start comfy"])
        #expect(await provider.createBodies.count == 1)
        #expect(await provider.stopCalls == 0)
        let file = origin.appendingPathComponent("final.safetensors")
        try await agent.download(runID: "previous-run", path: file.lastPathComponent, to: file)
        #expect(try Data(contentsOf: file) == weights)
        if failStart {
            try compute.jobs.dispatch(next.id, podID: pod.id, ceiling: 1.75, spend: 0.75)
            #expect(compute.jobs.records.last?.ceiling == 1 && compute.jobs.records.last?.baseline == 0)
        }
    }

    private func declineFirstRenderNotice(
        run: H3CockpitRun, job: ComputeJob, lease: ManagedRenderLease, compute: ComputeService,
        wire: ProductionAgentTransport
    ) async throws {
        let h3 = try #require(compute.gpu.modelTable.nativeRecipeRow(.minimaxH3))
        var notices: [ModelRow.License] = []
        compute.presentLicenceNotice = { notices.append($0); return false }
        try run.admitRender(job.id, at: lease.endpoint, totalCeiling: 1)
        await #expect(throws: CancellationError.self) { try await run.prepareRender(job.id, at: lease.endpoint) }
        #expect(notices == [h3.license])
        #expect(await wire.transitions.isEmpty)
        #expect(compute.jobs.records.last?.state == .waiting && compute.jobs.records.last?.ceiling == 1)
        compute.presentLicenceNotice = { _ in true }
    }

    private func verifyStoredOperationQuote(_ compute: ComputeService, in origin: URL) throws {
        // A date representable relative to 2001 can lose one bit in a take’s Unix-epoch JSON.
        let start = try #require(compute.gpu.saved?.started).timeIntervalSinceReferenceDate.nextUp
        compute.gpu.saved?.started = Date(timeIntervalSinceReferenceDate: start)
        compute.gpu.persist()
        let quote = try #require(ProductionOperationQuote(rental: compute.rental))
        var project = try ProductionProject.create(at: origin.appendingPathComponent("scene"))
        let scene = try project.createScene(named: "Desk")
        var take = try TakeRecord(
            takeID: UUID(), shotID: #require(scene.shots.first?.id), sceneRevision: 1,
            request: TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 5, graph: [:]), inputs: []
        )
        take.cost.operationQuote = quote
        _ = try project.publishNewTake(take, sceneID: scene.id)
        let restored = try project.attempt(take, sceneID: scene.id)
        #expect(restored.cost.operationQuote == ProductionOperationQuote(rental: compute.rental))
    }
}

private actor ProductionAgentTransport: HTTPTransport {
    let watchdog: WatchdogAgentTransport
    let failStart: Bool
    var captioning = true
    var comfyRun: String?
    var transitions: [String] = []

    init(watchdog: WatchdogAgentTransport, failStart: Bool) {
        self.watchdog = watchdog
        self.failStart = failStart
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        switch request.url?.path {
        case "/services":
            let inventory: [(String, [String], Bool)] = [
                ("trainer-aitoolkit", ["trainer-aitoolkit"], false),
                ("build-reference-asset", ["reference-builder"], false),
                ("vllm", [], captioning), ("comfy", ["comfy", "finishing"], comfyRun != nil),
            ]
            let services: [JSONValue] = inventory.map { name, capabilities, active in
                .object([
                    "name": .string(name),
                    "available": .bool(true),
                    "state": .string(active ? "running" : "idle"),
                    "run_id": name == "comfy" ? comfyRun.map(JSONValue.string) ?? .null : .null,
                    "versions": .object(["ComfyUI": .string("fixture")]), "activity": .string("idle"),
                    "capabilities": .array(capabilities.map(JSONValue.string)),
                ])
            }
            return HTTPResponse(status: 200, body: JSONValue.object(["services": .array(services)]).pythonDumpsData())
        case "/services/vllm/stop":
            captioning = false
            transitions.append("stop vllm")
            return HTTPResponse(status: 200)
        case "/services/comfy/start":
            transitions.append("start comfy")
            if failStart { return HTTPResponse(status: 409) }
            comfyRun = try JSONValue(parsing: request.httpBody ?? Data()).objectValue?["params"]?
                .objectValue?["run_id"]?.stringValue
            return HTTPResponse(status: 200)
        default: return try await watchdog.send(request)
        }
    }
}
