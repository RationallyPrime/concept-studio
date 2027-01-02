import ConceptCore
@testable import ConceptStudio
import Foundation
import MCP
import PrevisCore
import ShotsMedia
import Testing

/// An AI app starts paid jobs through the connector and the open window. RunPod and the labs are stand-ins.
@MainActor struct AgentJobTests {
    private let path = NSTemporaryDirectory() + "jobs-" + UUID().uuidString.prefix(8)

    private struct Studio {
        let session: StudioSession
        let wire: AgentRunPodWire
        let client: Client
        let film: Value
        let scene: SceneID
        let shot: ShotID

        var address: String {
            "scenes/\(scene)/shots/\(shot)"
        }

        @MainActor var budget: AgentBudget? {
            session.agentBudgets.all.last
        }

        func call(
            _ tool: String, _ arguments: [String: Value]
        ) async throws -> (answer: [String: Any], error: String?) {
            let result = try await client.callTool(name: tool, arguments: arguments.merging(["film": film]) { $1 })
            let text = try #require(result.content.first?.textValue)
            if result.isError == true { return ([:], text) }
            return try (#require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]), nil)
        }

        /// Starts a take of the film's shot, or returns why it wasn't.
        func take(_ more: [String: Value] = [:]) async throws -> (answer: [String: Any], error: String?) {
            try await call("start_job", more.merging(["kind": "take", "at": .string(address)]) { $1 })
        }
    }

    /// A film with one shot of the pier, rendered on the large card because that needs no Hugging Face account.
    private func open(acceptingLicence: Bool = true) async throws -> Studio {
        let session = makeTestSession()
        session.windowIsBusy = { false }
        session.compute.presentLicenceNotice = { _ in acceptingLicence }
        _ = await session.gpu.reviewLicence(for: .fl2va)
        session.rewriteShortShotPrompts = false
        var project = try ProductionProject.create(at: temporaryTestDirectory(), name: "City Lights")
        let scene = try project.createScene(named: "Pier")
        let shot = try #require(scene.shots.first)
        var plan = ShotPlan(writtenShot: "An empty pier.", requestedSeconds: 5)
        plan.serverlessQuality = .maximum
        try project.savePlan(
            plan, sceneID: scene.id, shotID: shot.id
        )
        let clip = temporaryTestDirectory().appendingPathExtension("mp4")
        try ProductionMovieFixture.copy(frames: shot.frameCount, to: clip)
        let wire = try AgentRunPodWire(
            route: .fl2va, movie: RunPodServerlessTests().movieStream(Data(contentsOf: clip)), executionMS: 700_000
        )
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { URL(fileURLWithPath: String(bytes: $0, encoding: .utf8) ?? "") }
        session.gpu.provider = RunPodProvider(key: "rpa_agent", transport: wire)
        session.filmAccounts.web = wire
        try session.recents.remember(project.directory)
        session.enterProduction(project)
        session.openToAIApps(at: path)
        let server = await StudioConnector(recents: session.recents, window: path, patience: 300).makeServer()
        let client = Client(name: "Test agent", version: "1")
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        try await client.connect(transport: clientSide)
        return Studio(
            session: session, wire: wire, client: client,
            film: .string(StudioConnector.id(for: project.directory.path)), scene: scene.id, shot: shot.id
        )
    }

    private func approve(_ dollars: Double, in studio: Studio) async throws -> Value {
        let asked = try await studio.call("request_budget", ["task": "Fix the coat", "amount_usd": .double(dollars)])
        let id = try #require((asked.answer["budget"] as? String).flatMap(UUID.init(uuidString:)))
        try studio.session.agentBudgets.approve(id)
        return .string(id.uuidString)
    }

    @Test func fiveDollarsPayForTakesUntilTheyAreUsed() async throws {
        let studio = try await open()
        let price = try await studio.take(["dry_run": true])
        let most = try #require(price.answer["mostUSD"] as? Double, "\(price.error ?? "")")
        #expect(await studio.wire.runs == 0)
        let budget = try await approve(5, in: studio)
        let store = try #require(studio.session.production)

        var refusal: String?
        for attempt in 1 ... 12 {
            let started = try await studio.take(["budget": budget])
            if let error = started.error {
                refusal = error
                break
            }
            let job = try #require((started.answer["job"] as? String).flatMap(UUID.init(uuidString:)))
            #expect(started.answer["at"] as? String == "\(studio.address)/takes/\(job.uuidString)")
            try #require(await eventually { !studio.session.busy })
            // The agent sees the result: a take in the film, under the name it got when it asked.
            let take = try store.take(sceneID: studio.scene, shotID: studio.shot, id: job)
            #expect(take.execution.state == .done && take.outputs.count == 1)
            let report = try await studio.call("request_budget", ["budget": budget]).answer
            #expect((report["jobs"] as? [[String: Any]])?.count == attempt)
            #expect((report["heldBackUSD"] as? Double) == 0)
        }
        let paid = try #require(studio.budget)
        #expect(refusal?.contains("Nothing was started") == true)
        #expect(paid.spending.count > 1)
        #expect(await studio.wire.runs == paid.spending.count)
        #expect(paid.spent <= 5 && paid.left < most)
        // Studio's own buttons choose takes, and the agent has its own tool for it.
        #expect(try store.edit(for: studio.scene).chosenTakeByShot.isEmpty)
    }

    @Test func aRunningTakeKeepsItsMoneyAndTheWindowsOnePlace() async throws {
        let studio = try await open()
        let budget = try await approve(5, in: studio)
        await studio.wire.hold()
        let first = try await studio.take(["budget": budget])
        #expect(first.error == nil)
        let second = try await studio.take(["budget": budget])
        #expect(second.error?.contains("busy") == true)
        #expect(studio.budget?.spending.count == 1)
        #expect(studio.budget?.held == studio.budget?.spending.first?.most)
        await studio.wire.release()
        try #require(await eventually { !studio.session.busy })
        #expect(studio.budget?.held == 0)
        #expect(await studio.wire.runs == 1)
    }

    @Test func whatOnlyThePersonCanAcceptStopsTheJobAndIsShownToThem() async throws {
        let studio = try await open(acceptingLicence: false)
        let budget = try await approve(5, in: studio)
        var asked = 0
        studio.session.compute.presentLicenceNotice = { _ in asked += 1; return false }
        let refused = try await studio.take(["budget": budget])
        #expect(refused.error?.contains("licence") == true)
        #expect(await eventually { asked == 1 })
        // Their no stands until they say yes themselves.
        #expect(try await studio.take(["budget": budget]).error?.contains("licence") == true)
        #expect(studio.budget?.spending.isEmpty == true)
        #expect(await studio.wire.runs == 0)
    }

    @Test func aMisplacedFieldOrAnUnapprovedBudgetStartsNothing() async throws {
        let studio = try await open()
        let asked = try await studio.call("request_budget", ["task": "Fix the coat", "amount_usd": 5])
        let budget = try Value.string(#require(asked.answer["budget"] as? String))
        #expect(try await studio.take(["budget": budget]).error?.contains("not approved") == true)
        #expect(try await studio.take().error?.contains("dry_run") == true)
        #expect(try await studio.take(["dry_run": true, "shape": "16:9"]).error?.contains("shape") == true)
        #expect(await studio.wire.runs == 0)
    }

    @Test func aMisspelledArgumentSpendsAndAsksForNothing() async throws {
        let studio = try await open()
        let budget = try await approve(5, in: studio)
        #expect(try await studio.take(["budget": budget, "dryRun": true]).error?.contains("dryRun") == true)
        #expect(try await studio.take(["budget": budget, "megapixel": 0.5]).error?.contains("megapixel") == true)
        #expect(studio.budget?.spending.isEmpty == true)
        #expect(await studio.wire.runs == 0)
        let asked = try await studio.call("request_budget", ["task": "Coat", "amount_usd": 5, "amountUSD": 1])
        #expect(asked.error?.contains("amountUSD") == true)
        #expect(studio.session.agentBudgets.all.count == 1)
    }

    @Test func aGPUAndASizeTheAgentNamesAreSavedOnTheShotAsOneStepOfUndo() async throws {
        let studio = try await open()
        let budget = try await approve(5, in: studio)
        func setup() throws -> (plan: ShotPlan, canvas: ShotCanvas) {
            let film = try #require(studio.session.production)
            let scene = try #require(film.scenes.first)
            let shot = try #require(scene.shots.first)
            return try (film.plan(sceneID: scene.id, shot: shot, scene: scene), shot.canvas)
        }
        do {
            let (session, film) = try (studio.session, #require(studio.session.production))
            let store = try session.editor(for: #require(film.scenes.first), in: film)
            var (plan, shot) = try (setup().plan, #require(film.scenes.first?.shots.first))
            try plan.setFrame(for: shot, aspect: .landscape, megapixels: 0.5, in: store) {
                try film.savePlan($0, sceneID: studio.scene, shotID: shot.id)
            }
            try store.flush()
            session.followFilm()
        }
        let before = try setup()
        let started = try await studio.take(["budget": budget, "gpu": "RTX PRO 6000", "megapixels": 1])
        #expect(started.error == nil)
        try #require(await eventually { !studio.session.busy })
        #expect(try setup() != before)
        // The shape stays the one that was chosen, at the size that was quoted.
        #expect(try setup().plan.namedAspect == before.plan.namedAspect)
        let shot = try #require(studio.session.production?.scenes.first?.shots.first)
        #expect(try ShotFrame(shot: shot, plan: setup().plan).resolution() == ShotCanvas(width: 1344, height: 768))
        let step = try #require(studio.session.filmUndo?.next.undo)
        #expect(step.author == .agent && step.app == "Test agent")
        _ = try studio.session.production?.history.undo()
        studio.session.followFilm()
        #expect(try setup() == before)
    }
}
