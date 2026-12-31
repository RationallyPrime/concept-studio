@testable import ConceptStudio
import Foundation
import Testing

/// A film renders on serverless workers while an adapter trains on its own pod.
@MainActor struct ServerlessBesideTrainingTests {
    private func trainingJob(in root: URL) -> ComputeJob {
        var job = ComputeJob(kind: .training, origin: root, state: .running)
        job.podID = "training-pod"
        job.remoteID = "run"
        return job
    }

    @Test func aTakeStartsBesideTrainingButTakesStillWaitTheirTurn() throws {
        let root = temporaryTestDirectory()
        let queue = try #require(URL(string: "https://api.runpod.ai/v2/render"))
        func take(_ shot: String) -> ComputeJob {
            var job = ComputeJob(kind: .render, origin: root)
            job.bookmark = Data()
            job.request = .productionTake(sceneID: "scene", shotID: shot)
            return job
        }
        let first = take("a"), second = take("b")
        let list = ComputeJobList(records: [trainingJob(in: root), first, second])
        list.resolveBookmark = { _ in root }
        #expect(throws: StudioError.self) {
            try list.dispatch(first.id, podID: "training-pod", ceiling: nil, spend: nil)
        }
        try list.dispatch(first.id, podID: nil, external: queue, ceiling: nil, spend: nil)
        try list.update(first.id, state: .running, remoteID: "job")
        #expect(throws: StudioError.self) {
            try list.dispatch(second.id, podID: nil, external: queue, ceiling: nil, spend: nil)
        }
        #expect(list.records.first?.state == .running)
    }

    @Test func aTrainingPodLeavesServerlessOpenAndKeepsItsIdleStop() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        _ = try await connectComputePod(to: session)
        #expect(session.gpu.hasRunningPod)
        session.compute.jobs.restore([trainingJob(in: temporaryTestDirectory())])
        _ = try session.requireServerlessComputeReady()

        var held = [Int]()
        for usesPod in [false, true] {
            session.perform("Working", usesPod: usesPod) { held.append(session.gpu.appWorkInFlight) }
            await session.task?.value
        }
        #expect(held == [0, 1])

        session.compute.jobs.restore([ComputeJob(kind: .render, origin: temporaryTestDirectory())])
        #expect(throws: StudioError.self) { try session.requireServerlessComputeReady() }
    }

    enum Start: CaseIterable { case button, manual, automatic }

    @Test(arguments: Start.allCases)
    func startTrainingCapturesLocalInputsDuringAnActiveSequence(_ start: Start) async throws {
        let prefs = IsolatedDefaults()
        let root = temporaryTestDirectory("train-beside-sequence")
        defer {
            prefs.remove()
            try? FileManager.default.removeItem(at: root)
        }
        let session = makeTestSession(preferences: prefs.defaults, computeURL: root.appendingPathComponent("jobs.json"))
        _ = try await connectComputePod(to: session)
        let project = try await captionedUploadProject(at: root.appendingPathComponent("adapter"))
        session.project = project
        session.gpu.projectFolder = project.directory
        session.gpu.trainingModelChosen = true
        let view = GPUJourneyView(session: session, step: .training)
        let jobs = session.compute.jobs
        var shot = ComputeJob(kind: .render, origin: root, state: .running)
        shot.request = .productionTake(sceneID: "scene", shotID: "one")
        shot.externalEndpoint = URL(string: "https://api.runpod.ai/v2/renderer")
        shot.remoteID = "render-1"
        jobs.restore([shot])
        if start != .button {
            let local = try await LocalTrainingDataset.prepare(projectFolder: project.directory)
            defer { local.remove() }
            let permits = jobs.permitsDispatch
            jobs.permitsDispatch = { _, _ in false }
            defer { jobs.permitsDispatch = permits }
            await #expect(throws: StudioError.self) {
                _ = try await session.gpu.admitComputeTraining(
                    session.repoID, output: session.trainingOutput, local: local, id: "queued-training"
                )
            }
        }
        let next = AsyncStream<Void>.makeStream()
        let id = shot.id
        session.perform("Rendering sequence", usesPod: false) {
            for await _ in next.stream {
                try Task.checkCancellation()
                try jobs.update(id, state: .done)
            }
        }
        defer { next.continuation.finish() }
        #expect(session.busy && view.canStartTraining)
        switch start {
        case .button: await view.startTraining()
        case .manual, .automatic:
            let waiting = try #require(jobs.records.first { $0.kind == .training && $0.state == .waiting })
            #expect(session.canStartWaitingJob(waiting))
            if start == .automatic { session.dispatchReadyComputeJob() } else { session.runWaitingComputeJob(waiting) }
            await session.editTask?.value
        }
        #expect(jobs.records.contains { $0.kind == .training && $0.state == .running })
        #expect(session.busy && !session.taskUsesPod)
        next.continuation.yield(())
        next.continuation.finish()
        await session.task?.value
        #expect(jobs.records.first { $0.id == id }?.state == .done)
        #expect(session.gpu.isTraining)
        await session.gpu.stopEverything()
    }

    @Test func quittingCanLeaveBothRunningAndStoppingNeverStrandsThePod() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        _ = try await connectComputePod(to: session)
        let root = temporaryTestDirectory()
        var take = ComputeJob(kind: .render, origin: root, state: .running)
        take.request = .productionTake(sceneID: "scene", shotID: "shot")
        take.externalEndpoint = URL(string: "https://api.runpod.ai/v2/render")
        take.remoteID = "job"
        session.compute.jobs.restore([trainingJob(in: root), take])

        let quit = StudioPrompt(kind: .stopWork(session.runningWork(for: .quit)), reply: StudioPromptReply())
        #expect(quit.title.contains("cloud GPU and serverless work"))
        #expect(quit.alternateTitle == "Leave both running")
        #expect(!session.runningWork(for: .closeProject).offerKeepRunning)

        // The take's project is missing, so its stop can't be confirmed. The pod must still stop billing.
        #expect(await !session.carryOut(.stop(discardingPendingResult: false)))
        #expect(!session.gpu.hasRunningPod)
        #expect(session.compute.hasServerlessWork)
    }

    @Test func captioningOnARentedGPUIsAdvancedUntilItIsInUse() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        let gpu = makeWorkspace(UnreachableAgentTransport(), preferences)
        try gpu.configure(runpodKey: "fixture", hubToken: "fixture", imageName: "fixture")
        await gpu.refreshOffers()
        session.gpu = gpu
        session.gpuKeysLoadedFor = gpu
        let controls = ShotControls(content: GPUJourneyView(session: session, step: .pods))
        defer { controls.close() }
        try await controls.requireText("Number of GPUs")
        #expect(!controls.containsText("Use this GPU for") && !session.showsCockpit)
        session.advancedUser = true
        try await controls.requireText("Use this GPU for")
        #expect(session.showsCockpit)
        session.gpu.rentsCaptionServer = true
        session.advancedUser = false
        try await controls.requireText("Use this GPU for")
    }
}
