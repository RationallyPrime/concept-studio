@testable import ConceptStudio
import Foundation
import MCP
import Testing

/// A connector and an open window over a real socket, in one process.
@MainActor struct WindowLinkTests {
    private let path = NSTemporaryDirectory() + "link-" + UUID().uuidString.prefix(8)
    /// The window answers on the main actor, which every other suite in the run uses too.
    private let patience: TimeInterval = 300

    private func connect(_ recents: RecentProjects) async throws -> Client {
        let server = await StudioConnector(recents: recents, window: path, patience: patience).makeServer()
        let client = Client(name: "Test agent", version: "1")
        let (clientSide, serverSide) = InMemoryTransport.makePair()
        try await server.start(transport: serverSide)
        try await client.connect(transport: clientSide)
        return client
    }

    private func film(_ name: String, in session: StudioSession) throws -> (ProductionProject, Value) {
        let project = try ProductionProject.create(at: temporaryTestDirectory(), name: name)
        try session.recents.remember(project.directory)
        return (project, .string(StudioConnector.id(for: project.directory.path)))
    }

    private func budget(_ result: CallTool.Result) throws -> [String: Any] {
        let text = try #require(result.content.first?.textValue)
        try #require(result.isError != true, "\(text)")
        return try #require(try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])
    }

    @Test func anAgentAsksThePersonApprovesAndAJobSettlesFromCompute() async throws {
        let session = makeTestSession()
        let (project, film) = try film("City Lights", in: session)
        let client = try await connect(session.recents)
        let ask: [String: Value] = ["film": film, "task": "Fix the coat", "amount_usd": 5]

        let closed = try await client.callTool(name: "request_budget", arguments: ask)
        #expect(closed.isError == true)
        #expect(closed.content.first?.textValue?.contains("isn’t open") == true)
        #expect(try await client.callTool(name: "read", arguments: ["film": film]).isError != true)

        session.openToAIApps(at: path)
        #expect(try await client.callTool(name: "request_budget", arguments: ask).isError == true)
        #expect(session.agentBudgets.all.isEmpty)
        session.enterProduction(project)
        let asked = try await budget(client.callTool(name: "request_budget", arguments: ask))
        #expect(asked["state"] as? String == "waiting")
        // An app that gave up waiting and asks again does not get a second budget.
        _ = try await client.callTool(name: "request_budget", arguments: ask)
        let saved = try #require(session.agentBudgets.all.first)
        #expect(session.agentBudgets.all.count == 1)
        #expect(saved.app == "Test agent")
        #expect(saved.filmName == "City Lights")

        try session.agentBudgets.approve(saved.id)
        var row = ComputeJob(kind: .render, origin: project.directory)
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        let price = ServerlessPost.Price(hourlyRate: 4, seconds: 900, account: "account")
        let job = AgentJob(id: row.id, kind: .render, title: "Take", most: MostItCanCost(serverless: [price]))
        try await session.agentBudgets.start(job, from: saved.id, film: saved.film) {
            row = try session.compute.jobs.enqueue(row, in: project.directory)
            return nil
        }.value
        let report: [String: Value] = ["film": film, "budget": .string(saved.id.uuidString)]
        let running = try await budget(client.callTool(name: "request_budget", arguments: report))
        #expect(running["heldBackUSD"] as? Double == 1)
        #expect(running["leftUSD"] as? Double == 4)
        try session.compute.jobs.update(row.id, state: .done, executionCost: 0.4)
        let ended = try await budget(client.callTool(name: "request_budget", arguments: report))
        #expect(ended["spentUSD"] as? Double == 0.4)
        #expect(ended["leftUSD"] as? Double == 4.6)
    }

    @Test func readingTheOpenFilmSaysWhatTheDirectorHasSelected() async throws {
        let session = makeTestSession()
        var (project, film) = try film("City Lights", in: session)
        let scene = try project.createScene(named: "Arrival")
        let shot = try #require(scene.shots.first)
        let client = try await connect(session.recents)
        session.openToAIApps(at: path)
        session.enterProduction(project)
        session.openScene(scene.id, shotID: shot.id)
        session.showShotStep(.cast)

        let answer = try await budget(client.callTool(name: "read", arguments: ["film": film]))
        let selected = try #require(answer["selected"] as? [String: Any])
        #expect(selected["shot"] as? String == "scenes/\(scene.id)/shots/\(shot.id)")
        #expect(selected["step"] as? String == ShotStep.cast.title)
    }

    @Test func twoConnectorsAtOnceEachGetTheirOwnAnswer() async throws {
        let session = makeTestSession()
        let (project, film) = try film("City Lights", in: session)
        session.enterProduction(project)
        session.openToAIApps(at: path)
        let clients = try await [connect(session.recents), connect(session.recents)]
        let calls = clients.enumerated().map { index, client in
            Task {
                try await client.callTool(name: "request_budget", arguments: [
                    "film": film, "task": .string("Task \(index)"), "amount_usd": 1,
                ]).content.first?.textValue
            }
        }
        for (index, call) in calls.enumerated() {
            #expect(try await call.value?.contains("Task \(index)") == true)
        }
        #expect(session.agentBudgets.waiting.count == 2)
    }

    @Test func aRequestItsCallerGaveUpOnOrAnotherProgramSentNeverArrives() async throws {
        var heard: [Data] = []
        try WindowLink.listen(at: path) { heard.append($0); return $0 }
        // The main actor is busy until the first `await`, as in a window with a file panel open.
        try {
            let caller = try LinkSocket()
            #expect(try caller.reach(path))
            #expect(caller.send(Data("gave up".utf8)))
        }()
        let other = Process(), input = Pipe()
        other.executableURL = URL(fileURLWithPath: "/usr/bin/nc")
        other.arguments = ["-U", path]
        other.standardInput = input
        other.standardOutput = Pipe()
        try other.run()
        try input.fileHandleForWriting.write(contentsOf: Data([0, 0, 0, 2]) + Data("hi".utf8))
        // It ends when the window hangs up on it.
        while other.isRunning {
            try await Task.sleep(for: .milliseconds(20))
        }
        let answer = try await WindowLink.ask(Data("wanted".utf8), at: path, patience: patience)
        #expect(answer == Data("wanted".utf8))
        #expect(heard == [Data("wanted".utf8)])
    }

    @Test func quittingMidwayAndAnotherVersionAreSaidPlainly() async throws {
        let server = try LinkSocket()
        try server.listen(at: path)
        DispatchQueue.global().async { _ = server.accept()?.receive() }
        await #expect { try await WindowLink.ask(Data("start".utf8), at: path) } throws: {
            if case WindowLink.Failure.cutOff = $0 { true } else { false }
        }
        let unknown = Data(#"{"version":2,"film":"f","action":{"approveBudget":{}}}"#.utf8)
        let answer = await makeTestSession().answer(unknown)
        guard case let .refused(reason) = answer else { return #expect(Bool(false), "An unknown request was accepted") }
        #expect(reason.contains("not the same version"))
    }

    @Test func aRequestWhileThePersonIsElsewhereIsAnnouncedAndOpensTheBudgets() async throws {
        let delivery = StudioNotificationsTests.Delivered()
        let notifications = StudioNotifications(
            delivery: delivery, preferences: isolatedPreferences(), isFront: { false }
        )
        let session = makeTestSession()
        session.agentBudgets.open(computeReadable: true)
        notifications.watch(session) {}
        _ = try session.agentBudgets.ask(film: "film", named: "Secret film", app: nil, task: "Secret", dollars: 1)
        for _ in 0 ..< 200 where delivery.shown.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        let shown = try #require(delivery.shown.first)
        #expect(delivery.asked == 1)
        #expect(!(shown.title + shown.body).contains("Secret"))
        delivery.clicked(shown.id)
        #expect(session.agentBudgets.isPresented)
    }
}
