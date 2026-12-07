import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
extension CockpitComfyClientTests {
    @Test func interruptedTakeResumesInItsProjectWithoutAnotherSubmission() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let graphURL = folder.appending(path: "workflow.json")
        let fixture = H3CockpitGraphTests().graphFixture()
        try AtomicFile.write(JSONValue.object(fixture).pythonDumpsData(), to: graphURL)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let disconnected = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"take-1"}"#), .init("{}", status: 502),
        ])
        defer { disconnected.invalidateAndCancel() }
        let run = H3CockpitRun(project: folder, preferences: prefs, session: disconnected, graphURL: graphURL)
        let list = ComputeJobTests.withGrants()
        run.computeJobs = list
        run.server = "https://comfy.invalid"
        run.inputs?.scene = "A departing train."
        run.render()
        run.render()
        await run.task?.value
        #expect(run.promptID == "take-1")
        let job = try #require(list.records.first)
        #expect(job.kind == .render && job.state == .submitted && job.remoteID == "take-1")
        #expect(job.podID == nil && job.externalEndpoint?.absoluteString == "https://comfy.invalid")
        #expect(run.problem.contains("502"))
        let sent = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(sent.map(\.httpMethod) == ["POST", "GET"])
        let body = try JSONValue(parsing: #require(sent.first?.httpBody)).objectValue
        #expect(body?["prompt"]?.objectValue?["127"]?.objectValue?["inputs"]?.objectValue?["scene"]?.stringValue
            == "A departing train.")

        let bytes = Data([0, 0, 0, 24, 102, 116, 121, 112])
        let output = #"{"filename":"final.mp4","type":"output","subfolder":"run"}"#
        let reconnected = CockpitComfyTestProtocol.session(replies: [
            .init(
                #"{"take-1":{"outputs":{"86":{"images":[\#(output)]}}}}"#
            ),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: bytes),
        ])
        defer { reconnected.invalidateAndCancel() }
        let reopened = H3CockpitRun(project: folder, preferences: prefs, session: reconnected, graphURL: graphURL)
        let restoredList = try ComputeJobTests.withGrants(records: JSONDecoder().decode(
            [ComputeJob].self,
            from: JSONEncoder()
                .encode(list.records)
        ))
        reopened.computeJobs = restoredList
        reopened.server = "https://different.invalid"
        reopened.resume()
        #expect(!reopened.working && reopened.hasPending)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
        reopened.server = run.server
        reopened.resume()
        await reopened.task?.value
        #expect(!reopened.hasPending && reopened.problem.isEmpty)
        #expect(restoredList.records.first?.id == job.id && restoredList.records.first?.state == .done)
        let movie = try #require(reopened.movie)
        #expect(movie.deletingLastPathComponent() == folder.appending(
            path: "renders/cockpit",
            directoryHint: .isDirectory
        ))
        #expect(try Data(contentsOf: movie) == bytes)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["GET", "GET"])
    }

    @Test func recoveredPreparationCanSubmitTheSameTakeFromItsOpenCockpit() async throws {
        let folder = temporaryTestDirectory("interrupted-render-preparation")
        defer { try? FileManager.default.removeItem(at: folder) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let studio = makeTestSession(preferences: prefs)
        let jobs = studio.compute.jobs
        jobs.makeBookmark = { Data($0.path.utf8) }
        jobs.resolveBookmark = { _ in folder }
        let endpoint = try #require(URL(string: "https://comfy.invalid"))
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"requeued"}"#),
            .init("{}", status: 502),
        ])
        defer { wire.invalidateAndCancel() }
        let run = H3CockpitRun(project: folder, preferences: prefs, session: wire)
        studio.cockpit = run
        run.server = endpoint.absoluteString
        let id = try run.queueRender()
        try jobs.dispatch(id, podID: nil, external: endpoint, ceiling: nil, spend: nil)
        let receiptURL = folder.appending(path: ".conceptstudio/cockpit/latest.json")
        try AtomicFile.write(JSONEncoder().encode(CockpitReceipt(takeID: id, server: endpoint)), to: receiptURL)

        jobs.restore(jobs.records)
        studio.cockpit = H3CockpitRun(project: folder, preferences: prefs, session: wire)
        #expect(studio.cockpit?.pendingTakeID == id)
        try studio.checkComputeJob(#require(jobs.records.first))
        await studio.task?.value
        let recovered = try #require(jobs.records.first)
        #expect(recovered.state == .waiting)
        #expect(!FileManager.default.fileExists(atPath: receiptURL.path))
        #expect(studio.cockpit?.hasPending == false)

        studio.runWaitingComputeJob(recovered)
        await studio.task?.value
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["POST", "GET"])
        #expect(jobs.records.first?.id == id && jobs.records.first?.remoteID == "requeued")
    }

    @Test func waitingRenderUsesTheApprovedGraphAfterControlsChange() async throws {
        let project = temporaryTestDirectory("compute-render-origin")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"queued-take"}"#), .init("{}", status: 502),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appendingPathComponent("absent")
        )
        run.server = "https://comfy.invalid"
        let jobs = ComputeJobTests.withGrants()
        run.computeJobs = jobs
        let reference = try jobs.enqueue(ComputeJob(kind: .referenceBuild, origin: project), in: project)
        try jobs.dispatch(reference.id, podID: "trainer", ceiling: 1, spend: 0)
        run.inputs?.scene = "The saved train crossing."
        run.render()
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.isEmpty })
        let waiting = try #require(jobs.records.last)
        #expect(waiting.state == .waiting && waiting.kind == .render)
        run.inputs?.scene = "A different scene."
        try jobs.update(reference.id, state: .done, detail: "Reference saved.", spend: 0.25)
        run.render(queued: waiting)
        await run.task?.value
        let body = try JSONValue(parsing: #require(CockpitComfyTestProtocol.script.withLock {
            $0.requests.first?.httpBody
        })).objectValue
        #expect(body?["prompt"]?.objectValue?["127"]?.objectValue?["inputs"]?.objectValue?["scene"]?.stringValue
            == "The saved train crossing.")
        #expect(jobs.records.last?.id == waiting.id && jobs.records.last?.remoteID == "queued-take")
    }

    @Test func queuedRenderUsesTheRentalMemoryProfileAndKeepsItsScene() async throws {
        let project = temporaryTestDirectory("compute-render-profile")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let run = H3CockpitRun(project: project, preferences: prefs, graphURL: project.appending(path: "absent"))
        let jobs = ComputeJobTests.withGrants()
        run.computeJobs = jobs
        run.inputs?.scene = "The train leaves the platform."
        try run.setValue(.bool(false), for: #require(run.field("50.profile.offload_text_encoder")))
        try run.queueRender()
        run.inputs?.scene = "A different take."

        let rental = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire())
        try rental.save(.init(
            name: "compact", account: SavedPod.fingerprint("configured-key"), gpuID: CockpitPodInventory.compactGPU,
            approvedRate: 1.39, id: "exact123", guardInstalled: true
        ))
        await rental.refresh()
        run.managedRental = rental
        let (_, prompt) = try run.captureRender(
            #require(jobs.records.first), at: #require(rental.readyURL),
            inputs: #require(run.inputs), graph: #require(run.graph)
        )
        let memory = try #require(prompt["50"]?.objectValue?["inputs"]?.objectValue)
        #expect(memory["profile"] == .string("32 GB · RTX 5090"))
        #expect(memory["profile.offload_text_encoder"] == .bool(true))
        #expect(memory["profile.tile_size"] == .int(512))
        #expect(prompt["127"]?.objectValue?["inputs"]?
            .objectValue?["scene"] == .string("The train leaves the platform."))

        let connected = ComputeJobTests.withGrants()
        run.computeJobs = connected
        run.server = try #require(rental.readyURL).absoluteString
        try run.setValue(.string("96 GB · RTX PRO 6000"), for: #require(run.field("50.profile")))
        try run.queueRender()
        let (_, custom) = try run.captureRender(
            #require(connected.records.first), at: #require(rental.readyURL),
            inputs: #require(run.inputs), graph: #require(run.graph)
        )
        #expect(custom["50"]?.objectValue?["inputs"]?.objectValue?["profile"] == .string("96 GB · RTX PRO 6000"))
    }

    @Test func validationOnlyVideoCannotQueuePaidPlatesBeforeRental() throws {
        let project = temporaryTestDirectory("compute-validation-only")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let run = H3CockpitRun(project: project, preferences: prefs, graphURL: project.appending(path: "absent"))
        let jobs = ComputeJobTests.withGrants()
        run.computeJobs = jobs
        try run.setValue(.bool(true), for: #require(run.field("gptImage")))
        try run.setValue(.string("A station platform."), for: #require(run.field("111.prompt")))
        try run.setValue(.bool(true), for: #require(run.field("15.validate_only")))
        for stage in H3CockpitGraph.Stage.allCases where stage != .gptImageOnly {
            run.selectStage(stage)
            #expect(throws: StudioError.self) { try run.queueRender() }
            #expect(jobs.records.isEmpty)
        }
        run.selectStage(.gptImageOnly)
        try run.queueRender()
        #expect(jobs.records.count == 1)
    }

    @Test func controlsSavedBeforeV4MoveToTheirNewNodes() throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let saved: JSONObject = [
            "29.value": .int(7), "31.value": .int(20), "41:117.unet_name": .string("mine.safetensors"),
            "218.nag_scale": .double(4.5), "15.crf": .int(18),
        ]
        try AtomicFile.write(
            JSONValue.object(saved).pythonDumpsData(),
            to: folder.appending(path: ".conceptstudio/cockpit/controls.json")
        )
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let run = H3CockpitRun(project: folder, preferences: prefs, graphURL: folder.appending(path: "absent"))
        #expect(run.inputs?.seed == 7)
        #expect(run.value(forID: "15.crf") == .int(18))
        #expect(run.value(forID: "41.unet_name") == .string("mine.safetensors"))
        #expect(run.value(forID: "300.nag_scale") == .double(4.5))
    }

    @Test func reopeningDuringSubmissionTracksTheSameTake() async throws {
        let project = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: project) }
        let graphURL = project.appending(path: "workflow.json")
        try AtomicFile.write(JSONValue.object(H3CockpitGraphTests().graphFixture()).pythonDumpsData(), to: graphURL)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"take-2"}"#), .init("{}", status: 502),
        ])
        defer { session.invalidateAndCancel() }
        let original = H3CockpitRun(project: project, preferences: prefs, session: session, graphURL: graphURL)
        original.server = "https://comfy.invalid"
        original.render()
        original.detach()
        let reopened = H3CockpitRun(project: project, preferences: prefs, session: session, graphURL: graphURL)
        #expect(reopened.hasPending && reopened.promptID == nil)
        reopened.render()
        await original.task?.value
        reopened.resume()
        await reopened.task?.value
        #expect(reopened.promptID == "take-2")
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["POST", "GET"])
    }

    @Test func timedOutSubmissionFindsTheQueuedTakeAndChecksHistoryAgainWhenItFinishes() async throws {
        let project = temporaryTestDirectory("cockpit-recover-queue")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [.init(failure: .timedOut)])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appending(path: "absent")
        )
        run.server = "https://comfy.invalid"
        run.selectStage(.generateOnly)
        try run.setValue(.string("increment"), for: #require(run.field("seedBehavior")))
        let seed = try #require(run.value(forID: "15.seed")?.intValue)
        run.render()
        let receipt = project.appending(path: ".conceptstudio/cockpit/latest.json")
        let take = try #require(JSONValue(parsing: Data(contentsOf: receipt)).objectValue?["takeID"]?.stringValue)
        let queue = #"""
        {"queue_running":[],"queue_pending":[
          [0,"another",{},{"client_id":"different"},[]],
          [1,"queued",{},{"client_id":"\#(take)"},["71"]]
        ]}
        """#
        let empty = #"{"queue_running":[],"queue_pending":[]}"#
        let done = #"{"queued":{"outputs":{"71":{"text":["The pod kept the matching take."]}}}}"#
        CockpitComfyTestProtocol.script.withLock {
            $0.replies += [.init(queue), .init("{}"), .init(empty), .init(done)]
        }
        await run.task?.value
        #expect(!run.hasPending && run.problem.isEmpty)
        #expect(run.lastReport == "The pod kept the matching take.")
        #expect(run.value(forID: "15.seed")?.intValue == seed + 1)
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "GET", "GET", "GET"])
        #expect(requests.compactMap { $0.url?.path() } == [
            "/prompt",
            "/queue",
            "/history/queued",
            "/queue",
            "/history/queued",
        ])
        let body = try JSONValue(parsing: #require(requests.first?.httpBody)).objectValue
        #expect(body?["client_id"]?.stringValue == take)
    }

    @Test func checkTakeRecoversAnUnknownPromptIDFromHistoryAfterReopening() async throws {
        let project = temporaryTestDirectory("cockpit-recover-history")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let disconnected = CockpitComfyTestProtocol.session(replies: [
            .init(failure: .timedOut), .init("{}", status: 502), .init("{}", status: 502),
        ])
        defer { disconnected.invalidateAndCancel() }
        let graphURL = project.appending(path: "absent")
        let original = H3CockpitRun(project: project, preferences: prefs, session: disconnected, graphURL: graphURL)
        original.server = "https://comfy.invalid"
        original.selectStage(.generateOnly)
        original.render()
        await original.task?.value
        #expect(original.hasPending && original.promptID == nil)
        #expect(original.problem.contains("Check Take"))
        let request = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first })
        let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
        let take = try #require(body?["client_id"]?.stringValue)
        let result = #"""
        {"saved":{
          "prompt":[1,"saved",{},{"client_id":"\#(take)"},["71"]],
          "outputs":{"71":{"text":["Found it in history."]}}
        }}
        """#
        let reconnected = CockpitComfyTestProtocol.session(replies: [
            .init("{}", status: 502), .init(result), .init(result),
        ])
        defer { reconnected.invalidateAndCancel() }
        let reopened = H3CockpitRun(project: project, preferences: prefs, session: reconnected, graphURL: graphURL)
        reopened.resume()
        await reopened.task?.value
        #expect(!reopened.hasPending && reopened.problem.isEmpty)
        #expect(reopened.lastReport == "Found it in history.")
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.map(\.httpMethod) == ["GET", "GET", "GET"])
        #expect(requests.compactMap { $0.url?.path() } == ["/queue", "/history", "/history/saved"])
    }

    @Test func stoppedPodWithNoMatchingQueueOrHistoryUnlocksRender() async throws {
        let project = temporaryTestDirectory("cockpit-missing-take")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let queue = #"{"queue_running":[[3,"someone-elses-job",{},{},["86"]]],"queue_pending":[]}"#
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"missing"}"#), .init("{}"), .init(queue), .init("{}"),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appending(path: "absent")
        )
        run.server = "https://comfy.invalid"
        run.render()
        await run.task?.value
        #expect(!run.hasPending && !run.working && run.status.isEmpty)
        #expect(run.problem.contains("no longer has this take") && run.problem.contains("restarted"))
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.map(\.httpMethod) == ["POST", "GET", "GET", "GET"])
        #expect(requests.compactMap { $0.url?.path() } == ["/prompt", "/history/missing", "/queue", "/history/missing"])
    }

    @Test func unstructuredBadRequestUnlocksRenderWithoutLookups() async throws {
        let project = temporaryTestDirectory("cockpit-rejected-no-details")
        defer { try? FileManager.default.removeItem(at: project) }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [.init(status: 400, headers: [:])])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appending(path: "absent")
        )
        run.server = "https://comfy.invalid"
        run.render()
        await run.task?.value
        #expect(!run.hasPending && run.problem.contains("HTTP 400"))
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map(\.httpMethod) } == ["POST"])
    }
}
