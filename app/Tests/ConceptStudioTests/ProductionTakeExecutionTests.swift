import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
private struct ExecutionFixture {
    let folder: URL
    let project: ProductionProject
    let scene: String
    let shot: String
    let jobs = ComputeJobList()
    let endpoint: URL

    init(endpoint: URL = URL(string: "https://render.invalid")!) throws {
        self.endpoint = endpoint
        folder = temporaryTestDirectory("production-execution")
        var project = try ProductionProject.create(at: folder)
        let created = try project.createScene(named: "Test set")
        scene = created.id
        shot = try #require(created.shots.first?.id)
        self.project = project
        jobs.makeBookmark = { Data($0.path.utf8) }
        jobs.resolveBookmark = { try URL(fileURLWithPath: #require(String(data: $0, encoding: .utf8))) }
    }

    func take(inputs: [TakeInput] = [], recipe: ShotRecipe = .clip, frames: Int = 20) -> TakeRecord {
        let graph: JSONObject = [
            "71": .object(["inputs": .object(["image": .array([.string("92"), .int(0)])])]),
            "92": .object(["inputs": .object(["image": .string("draft.png")])]),
        ]
        return TakeRecord(
            takeID: UUID(),
            shotID: shot,
            sceneRevision: 7,
            request: TakeRequest(recipeID: recipe, seed: 123, expectedFrameCount: frames, graph: graph),
            inputs: inputs
        )
    }

    func admit(_ take: TakeRecord) throws {
        try jobs.enqueueTakes([take], sceneID: scene, in: project, budget: 2)
        try jobs.dispatch(take.id, podID: nil, external: endpoint, ceiling: 2, spend: 0)
    }

    func read(_ take: TakeRecord) throws -> TakeRecord {
        try project.take(sceneID: scene, shotID: shot, id: take.id)
    }

    func renderer(_ wire: URLSession, telemetry: StudioTelemetry = .shared) throws -> TakeRenderer {
        try TakeRenderer(
            project: project,
            sceneID: scene,
            endpoint: endpoint,
            jobs: jobs,
            session: wire,
            telemetry: telemetry
        )
    }

    func history(_ names: [String], failure: Bool = false) -> CockpitComfyTestProtocol.Reply {
        let items = names.map { #"{"filename":"\#($0)","type":"output","subfolder":"job"}"# }.joined(separator: ",")
        let event = failure ? "execution_error" : "execution_success"
        return .init("""
        {"p":{"status":{"completed":true,"messages":[["execution_start",{"timestamp":1000}],
        ["\(event)",{"timestamp":5000,"exception_message":"Out of memory"}]]},"outputs":{"71":{"images":[\(items)]}}}}
        """)
    }

    func clean() {
        try? FileManager.default.removeItem(at: folder)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionTakeRecoversUnacknowledgedPOSTAndInterruptedSecondDownload() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let source = f.folder.appending(path: "guide.png")
        try Data("original-guide".utf8).write(to: source)
        let input = try f.project.retainTakeInput(
            source,
            role: "reference",
            slot: "cast",
            sourceID: "id/picture",
            socket: .init(node: "92", input: "image")
        )
        let take = f.take(inputs: [input])
        try f.admit(take)
        try Data("replacement-guide".utf8).write(to: source)
        let stagedName = input.digest + ".png"
        let lost = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"name":"\#(stagedName)"}"#), .init(failure: .networkConnectionLost),
            .init(#"{"queue_pending":[],"queue_running":[]}"#), .init("{}"),
        ])
        defer { lost.invalidateAndCancel() }
        await #expect(throws: StudioError.self) { try await f.renderer(lost).submit(take, rental: nil, approve: {}) }
        let captured = CockpitComfyTestProtocol.script.withLock { $0.requests }
        let post = try #require(captured.first { $0.url?.lastPathComponent == "prompt" }?.httpBody)
        let receipt = try f.read(take)
        let recorded = try Data(contentsOf: f.folder.appending(path: #require(receipt.request.submittedPath)))
        #expect(post == recorded)
        #expect(try JSONValue(parsing: post).objectValue?["client_id"] == .string(take.id.uuidString))
        #expect(receipt.request.controls["92.image"] == .string(stagedName))
        #expect(receipt.inputs.first?.stagedName == stagedName)
        #expect(receipt.execution.submittedAt != nil && receipt.execution.promptID == nil)
        #expect(captured.first?.httpBody?.range(of: Data("original-guide".utf8)) != nil)
        let queue = #"{"queue_running":[[1,"p",{},{"client_id":"\#(take.id.uuidString)"},[]]],"queue_pending":[]}"#
        let movie = f.folder.appending(path: "fixture.mp4")
        try ProductionMovieFixture.copy(frames: 20, to: movie)
        let files = ["take.mp4", "report.txt", "still.png"]
        let partial = try CockpitComfyTestProtocol.session(replies: [
            .init(queue), f.history(files),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(contentsOf: movie)),
            .init(failure: .networkConnectionLost),
        ])
        defer { partial.invalidateAndCancel() }
        await #expect(throws: StudioError.self) { try await f.renderer(partial).resume(take) }
        #expect(try f.read(take).outputs.count == 1)
        #expect(f.jobs.records.first?.state == .collecting)
        #expect(CockpitComfyTestProtocol.script.withLock { !$0.requests.contains { $0.httpMethod == "POST" } })
        let recovered = CockpitComfyTestProtocol.session(replies: [
            .init(status: 200, headers: ["Content-Type": "text/plain"], body: Data("pass".utf8)),
            .init(status: 200, headers: ["Content-Type": "image/png"], body: Data([1, 2])),
        ])
        defer { recovered.invalidateAndCancel() }
        let renderer = try f.renderer(recovered)
        try await renderer.resume(take)
        try await renderer.resume(take)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.lastPathComponent } } == [
            "view",
            "view",
        ])
        let saved = try f.read(take)
        #expect(saved.playableOutput?.media?.frameCount == 20)
        #expect(saved.outputs.map(\.server.filename) == files)
        #expect(saved.execution.promptID == "p" && saved.execution.deliveredAt != nil)
        #expect(saved.execution.remoteStartedAt == Date(timeIntervalSince1970: 1))
        #expect(saved.execution.remoteFinishedAt == Date(timeIntervalSince1970: 5))
        #expect(f.jobs.records.first?.state == .done)
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.shot).map(\.id) == [take.id])
    }

    @Test func productionTakeRequiresApprovalAndPreservesRejectedReceipt() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let takes = [f.take(), f.take()]
        try f.jobs.enqueueTakes(takes, sceneID: f.scene, in: f.project, budget: 1)
        let wire = CockpitComfyTestProtocol.session(replies: [.init(
            #"{"error":{"message":"Bad value"}}"#,
            status: 400
        )])
        defer { wire.invalidateAndCancel() }
        let renderer = try f.renderer(wire)
        for (index, take) in takes.enumerated() {
            try f.jobs.dispatch(take.id, podID: nil, external: f.endpoint, ceiling: 1, spend: 0)
            await #expect(throws: (any Error).self) {
                try await renderer.submit(take, rental: nil) {
                    if index == 0 { throw StudioError.message("Spending guard unavailable.") }
                }
            }
            let saved = try f.read(take)
            #expect(saved.execution.state == .failed && saved.execution.failure != nil)
            #expect((index == 0) == (saved.execution.submittedAt == nil))
        }
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.count } == 1)
    }

    @Test(arguments: [false, true]) func productionLongTakeRequiresContinuousMeasuredMovie(short: Bool) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let frames = ShotPlan.frameCount(seconds: 60)
        let take = f.take(recipe: .longTake, frames: frames)
        try f.admit(take)
        let file = f.folder.appending(path: "long.mp4")
        let count = short ? 30 : frames
        try ProductionMovieFixture.copy(frames: count, to: file)
        let wire = try CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history(["long.mp4"]),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(contentsOf: file)),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let saved = try f.read(take)
        #expect(saved.outputs.first?.media?.frameCount == count)
        #expect(saved.execution.state == (short ? .failed : .done))
        #expect(short == (saved.playableOutput == nil))
    }

    @Test func productionPartialOutputsStayWithFailedTake() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let take = f.take()
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history(["result.png"], failure: true),
            .init(status: 200, headers: ["Content-Type": "image/png"], body: Data([1])),
        ])
        defer { wire.invalidateAndCancel() }
        let suite = IsolatedDefaults()
        defer { suite.remove() }
        let spy = ReportSpy()
        let reports = StudioTelemetry(preferences: suite.defaults, transport: spy, diagnosticsEnabled: false)
        reports.launch()
        reports.continueFromSheet()
        let renderer = try f.renderer(wire, telemetry: reports)
        try await renderer.submit(take, rental: nil, approve: {})
        try await renderer.resume(take)
        let bodies = spy.bodies.dropFirst().compactMap { String(bytes: $0, encoding: .utf8) }
        #expect(bodies.count == 2)
        #expect(bodies.first?.contains("Render submitted") == true)
        #expect(bodies.last?.contains("Render ended") == true && bodies.last?.contains("failed") == true)
        #expect(bodies.allSatisfy { !$0.contains("Out of memory") && !$0.contains("result.png") })
        let saved = try f.read(take)
        #expect(saved.execution.failure?.contains("Out of memory") == true)
        #expect(saved.outputs.map(\.role) == [.partial])
        #expect(f.jobs.records.first?.state == .failed)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionReplayStagesFrozenPictureAndCheckpointInsteadOfTheirReplacements() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(prefs, wire: wire)
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        let picture = f.folder.appending(path: "source.png")
        let weight = f.folder.appending(path: "checkpoint.safetensors")
        try Data("frozen picture".utf8).write(to: picture)
        let originalWeight = Data(repeating: 77, count: 4 * 1024 * 1024 + 9)
        try originalWeight.write(to: weight)
        let inputs = try [
            f.project.retainTakeInput(
                picture,
                role: "reference",
                slot: "Nora",
                sourceID: "picture",
                socket: .init(node: "92", input: "image")
            ),
            f.project.retainTakeInput(
                weight,
                role: "adapter",
                slot: "Coat",
                sourceID: "adapter/run/checkpoint",
                strength: 0.6,
                socket: CockpitLoRAValues.rows
            ),
        ]
        try Data("replaced".utf8).write(to: picture)
        try Data("new training run".utf8).write(to: weight)
        var original = f.take(inputs: inputs)
        original.request.graph["155"] = .object(["inputs": .object(["text": .string(""), "loras": .array([])])])
        original.execution.promptID = "first-attempt"
        var replay = try f.project.replay(original)
        let name = "conceptstudio/" + inputs[1].digest + ".safetensors"
        let scripted = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"name":"\#(inputs[0].digest).png"}"#),
            .init("{}"), .init(#"["\#(name)"]"#),
        ])
        defer { scripted.invalidateAndCancel() }
        let graph = try await f.renderer(scripted).stagedGraph(for: &replay, rental: rental)
        #expect(replay.id != original.id && replay.parentTakeID == original.id)
        #expect(replay.inputs.map(\.digest) == inputs.map(\.digest))
        #expect(graph["92"]?.objectValue?["inputs"]?.objectValue?["image"] == .string(inputs[0].digest + ".png"))
        #expect(graph["155"]?.objectValue?["inputs"]?.objectValue?["text"] == .string("<lora:\(name):0.6>"))
        let installs = await wire.requests.filter { $0.url?.path() == "/take-input" }
        #expect(installs.count == 2)
        #expect(installs.allSatisfy { $0.value(forHTTPHeaderField: "X-Input-Digest") == inputs[1].digest })
        #expect(installs.allSatisfy { $0.value(forHTTPHeaderField: "X-Take-ID") == replay.id.uuidString })
        #expect(installs.compactMap(\.httpBody).reduce(Data(), +) == originalWeight)
        #expect(throws: StudioError.self) {
            try f.jobs.enqueueTakes([replay], sceneID: f.scene, in: f.project, budget: 2)
        }
        #expect(f.jobs.records.isEmpty)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionQueuePersistsCancellationAndKeepsCockpitAttemptsIndependent() throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let take = f.take()
        try f.jobs.enqueueTakes([take], sceneID: f.scene, in: f.project, budget: 2)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let cockpit = H3CockpitRun(project: f.folder, preferences: prefs)
        cockpit.computeJobs = f.jobs
        let cockpitID = try cockpit.queueRender()
        #expect(cockpitID != take.id && f.jobs.records.count == 2)
        try f.jobs.cancelWaiting(take.id)
        let cancelled = try f.read(take)
        #expect(cancelled.execution.state == .failed && cancelled.execution.submittedAt == nil)
        #expect(cancelled.execution.failure == f.jobs.records.first?.detail)
        #expect(f.jobs.records.last?.state == .waiting)
    }

    @Test func productionQueueRollsBackBatchWhenComputeCannotSave() throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        f.jobs.save = { _ in throw StudioError.message("Disk full") }
        #expect(throws: StudioError.self) {
            try f.jobs.enqueueTakes([f.take(), f.take()], sceneID: f.scene, in: f.project, budget: 2)
        }
        #expect(f.jobs.records.isEmpty)
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.shot).isEmpty)
    }

    @Test func productionQueueRefusesToRentForOutstandingLegacyReceipt() throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let legacy = CockpitReceipt(takeID: UUID(), server: f.endpoint)
        try AtomicFile.write(
            JSONEncoder().encode(legacy),
            to: f.folder.appending(path: ".conceptstudio/cockpit/latest.json")
        )
        #expect(throws: StudioError.self) {
            try f.jobs.enqueueTakes([f.take()], sceneID: f.scene, in: f.project, budget: 2)
        }
        #expect(f.jobs.records.isEmpty)
        #expect(try f.project.takes(sceneID: f.scene, shotID: f.shot).isEmpty)
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionTakeRechecksSpendingGuardAfterStaging() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let picture = f.folder.appending(path: "key.png")
        try Data("key".utf8).write(to: picture)
        let input = try f.project.retainTakeInput(
            picture,
            role: "startFrame",
            slot: "start",
            sourceID: "key",
            socket: .init(node: "92", input: "image")
        )
        let wire = CockpitComfyTestProtocol.session(replies: [.init(#"{"name":"\#(input.digest).png"}"#)])
        defer { wire.invalidateAndCancel() }
        let take = f.take(inputs: [input])
        try f.admit(take)
        var approvals = 0
        await #expect(throws: StudioError.self) {
            try await f.renderer(wire).submit(take, rental: nil) {
                approvals += 1
                if approvals == 2 { throw StudioError.message("Cap reached during staging.") }
            }
        }
        #expect(approvals == 2)
        #expect(try f.read(take).execution.submittedAt == nil)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.path() } } == ["/upload/image"])
    }
}

private final class ProductionRecoveryTestProtocol: CockpitComfyTestProtocol {
    override static func canInit(with request: URLRequest) -> Bool {
        request.url?.host() == "p3-recover.invalid"
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: [true, false]) func productionRecoveryOnlyReopensUnsubmittedPreparation(sent: Bool) async throws {
        let endpoint = try #require(URL(string: "https://p3-recover.invalid"))
        let f = try ExecutionFixture(endpoint: endpoint)
        defer { f.clean() }
        var take = f.take()
        try f.admit(take)
        if sent {
            // Persisted just before POST, even if Compute never stored its next transition.
            take.execution.submittedAt = Date()
            take.execution.server = endpoint
            take.execution.state = .unknown
            try f.project.saveTake(take, sceneID: f.scene)
        }
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let studio = makeTestSession(preferences: prefs)
        let jobs = studio.compute.jobs
        jobs.restore(f.jobs.records)
        jobs.resolveBookmark = { _ in f.folder }
        let replies: [CockpitComfyTestProtocol.Reply] = sent ? [
            .init(#"{"queue_running":[[1,"p",{},{"client_id":"\#(take.id.uuidString)"},[]]],"queue_pending":[]}"#),
            .init("{}"), .init(#"{"queue_running":[[1,"p",{},{},[]]],"queue_pending":[]}"#),
        ] : []
        let stub = CockpitComfyTestProtocol.session(replies: replies)
        defer { stub.invalidateAndCancel() }
        #expect(URLProtocol.registerClass(ProductionRecoveryTestProtocol.self))
        defer { URLProtocol.unregisterClass(ProductionRecoveryTestProtocol.self) }
        try studio.checkComputeJob(#require(jobs.records.first))
        if sent {
            try #require(await eventually(within: 5) {
                CockpitComfyTestProtocol.script.withLock { $0.requests.count >= 3 }
            })
            studio.cancel()
        }
        await studio.task?.value
        let saved = try f.read(take)
        #expect(saved.id == take.id && !studio.busy)
        #expect(sent == (saved.execution.submittedAt != nil))
        #expect(saved.execution.promptID == (sent ? "p" : nil))
        #expect(jobs.records.first?.state == (sent ? .submitted : .waiting))
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.allSatisfy { $0.httpMethod == "GET" } })
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func productionReopenKeepsCommittedTakesAndResolvesInterruptedBatchWithoutDispatch() throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let committed = f.take(), orphan = f.take()
        try f.jobs.enqueueTakes([committed], sceneID: f.scene, in: f.project, budget: 1)
        let first = try f.project.publishNewTake(orphan, sceneID: f.scene)
        let stage = first.deletingLastPathComponent().appending(path: ".new-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: true)
        let reopened = try ProductionProject.open(at: f.folder)
        let visible = try f.jobs.shotTakes(in: reopened, sceneID: f.scene, shotID: f.shot)
        #expect(visible.count == 2)
        #expect(try f.read(committed).execution.state == .waiting)
        let recovered = try f.read(orphan)
        #expect(recovered.execution.state == .failed && recovered.execution.submittedAt == nil)
        #expect(f.jobs.records.map(\.id) == [committed.id])
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: ["typed", "generated", "failed", "timeout", "unavailable"])
    func renderSubmitsWithBestEffortRunName(outcome: String) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let scene = try #require(f.project.scenes.first)
        let shot = try #require(scene.shots.first)
        var plan = ShotPlan(writtenShot: "The figure crosses the hall.")
        plan.runName = outcome == "typed" ? "  My own name  " : ""
        plan.controls["35.style"] = .string("Cinematic CG animation")
        plan.controls["35.soundscape"] = .string("Footsteps echo.")
        plan.controls["35.music"] = .string("Low strings.")
        plan.controls["15.notes"] = .string("Internal note")
        let catalog = #"{"data":[{"id":"claude-haiku-5-5"}]}"#
        let reply = #"{"content":[{"type":"text","text":"{\"name\":\"Hallway Crossing\"}"}],"stop_reason":"end_turn"}"#
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(catalog),
            RunNameTestTransport.reply(reply, status: outcome == "failed" ? 503 : 200),
        ], stallPOST: outcome == "timeout")
        defer { Task { await transport.releasePOST() } }
        let keys = StaticKeyStore(outcome == "unavailable" ? [:] : [.anthropic: "key", .openai: "fallback-key"])
        let namer = try transport.namer(keys: keys)
        let take = try await f.project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), runNamer: namer
        ) { _ in throw CancellationError() }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let saved = try f.read(take)
        let expected = outcome == "typed" ? plan.runName : outcome == "generated" ? "Hallway Crossing" : ""
        #expect(saved.runName == expected)
        #expect(saved.execution.promptID == "p")
        let submitted = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: submitted).objectValue?["prompt"]?.objectValue)
        #expect(H3CockpitGraph.Draft(nodes).input("15", "run_name") == .string(take.id.uuidString))
        let requests = await transport.requests
        if outcome == "typed" || outcome == "unavailable" {
            #expect(requests.isEmpty)
        } else {
            #expect(requests.map(\.httpMethod) == ["GET", "POST"])
            let post = try JSONValue(parsing: #require(requests.last?.httpBody))
            let messages = try #require(post.objectValue?["messages"]?.arrayValue)
            #expect(messages.count == 1)
            #expect(messages.first?.objectValue?["content"]?.arrayValue == [
                .object(["type": .string("text"), "text": .string("""
                Style: Cinematic CG animation
                Shot: The figure crosses the hall.
                Soundscape: Footsteps echo.
                Music: Low strings.
                """)]),
            ])
        }
    }

    @Test(arguments: [24, 40])
    func longTakeSubmitsWriterBeatsAndLeavesThePlanIntact(seconds: Int) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: Double(seconds))
        let shot = scene.shots[0]
        let direction = "  The figure crosses the hall.\nThe camera follows.  "
        var plan = ShotPlan(writtenShot: direction, requestedSeconds: Double(seconds))
        plan.controls["35.soundscape"] = .string("Footsteps echo.")
        plan.controls["35.music"] = .string("Low strings.")
        plan.controls["15.notes"] = .string("Keep the wide composition.")
        try f.project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let take = try await f.project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let post = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: post).objectValue?["prompt"]?.objectValue)
        let draft = H3CockpitGraph.Draft(nodes)
        let count = seconds == 24 ? 2 : 4
        #expect(draft.input("27", "shot_count") == .int(count))
        #expect(draft.input("127", "scene") == .string(direction))
        #expect(draft.input("127", "backend") == .string("OpenRouter"))
        #expect(draft.input("127", "openrouter_model") == .string("anthropic/claude-sonnet-5.5"))
        #expect(draft.input("127", "options") == .array([.string("140"), .int(0)]))
        #expect(draft.input("35", "soundscape") == .string("Footsteps echo."))
        #expect(draft.input("35", "music") == .string("Low strings."))
        #expect(draft.input("15", "notes") == .string("Keep the wide composition."))
        #expect(draft.input("15", "run_name") == .string(take.id.uuidString))
        #expect(nodes["236"] == nil && draft.input("162", "any_02") == .array([.string("35"), .int(0)]))
        #expect(try draft.reachable(from: ["71"])["127"] != nil)
        let inputs = try #require(nodes["35"]?.objectValue?["inputs"]?.objectValue)
        #expect(inputs.keys.filter { $0.hasPrefix("text_") }.count == count)
        for index in 0 ..< count {
            #expect(draft.input("35", "text_\(index + 1)") == .array([.string("127"), .int(index)]))
        }
        #expect(try f.project.plan(sceneID: scene.id, shot: shot) == plan)
    }

    @Test func productionTakeCollectsH3RuntimeSeedAndPromptsBesideItsMovie() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let take = f.take()
        try f.admit(take)
        let movie = f.folder.appending(path: "fixture.mp4")
        try ProductionMovieFixture.copy(frames: 20, to: movie)
        let history = """
        {"p":{"status":{"completed":true},"outputs":{"71":{"images":[
        {"filename":"take.mp4","subfolder":"runs/one","type":"output"}],"mmh3_run":[{"run":"one","number":4}]}}}}
        """
        let runtime = """
        {"clips":{"1":{"video":"other.mp4","prompt":"another clip"},
        "2":{"video":"take.mp4","seed":7531,"prompt":"The exact encoded prompt.",
        "take":{"beats":[{"index":2,"text":"draft","prompt":"first resolved beat"},
                          {"index":3,"text":"draft","prompt":"second resolved beat"}]}}}}
        """
        let wire = try CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), .init(history),
            .init(status: 200, headers: ["Content-Type": "video/mp4"], body: Data(contentsOf: movie)),
            .init(runtime), .init(
                status: 200,
                headers: ["Content-Type": "text/plain"],
                body: Data("resolved prompt".utf8)
            ),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let saved = try f.read(take)
        #expect(saved.request.seed == 123 && saved.execution.resolvedClip?["seed"] == .int(7531))
        #expect(saved.execution.runNumber == 4)
        #expect(saved.execution.submittedBeatPrompts == ["first resolved beat", "second resolved beat"])
        #expect(saved.execution.submittedPrompt == "The exact encoded prompt.")
        #expect(saved.outputs.map(\.server.filename) == ["take.mp4", "manifest.json", "prompts.txt"])
    }
}

extension CockpitComfyClientTests {
    @Test func productionLeaseUsesItsGPUProfileAndRefusesIncompatibleExplicitOverrides() throws {
        let preset = try H3CockpitGraph.bundled()
        let graph = try preset.prompt(
            for: .init(scene: "Take", seconds: 10, shotCount: 1, seed: 123),
            stage: .generateOnly,
            branches: H3CockpitGraph.defaultBranches,
            overrides: [:]
        )
        var request = TakeRequest(recipeID: .clip, seed: 123, expectedFrameCount: 243, graph: graph)
        let compact = try request.draft(forGPU: CockpitPodInventory.compactGPU)
        #expect(compact.input("50", "profile") == .string("32 GB · RTX 5090"))
        #expect(compact.input("50", "profile.attention_head_chunks") == .int(4))
        request.automaticVRAMProfile = false
        #expect(throws: StudioError.self) { try request.draft(forGPU: CockpitPodInventory.compactGPU) }
        #expect(try request.draft(forGPU: CockpitRentalWire.proGPU).nodes == graph)
    }
}
