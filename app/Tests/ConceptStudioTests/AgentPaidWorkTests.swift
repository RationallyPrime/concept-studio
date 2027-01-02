import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// What an AI app's voice lines, RefPacks and training runs hold back and what they settle at.
@MainActor struct AgentPaidWorkTests {
    private struct Studio {
        let session: StudioSession
        let film: String
        let budget: UUID

        @MainActor var spending: AgentBudget.Spending? {
            session.agentBudgets.all.first?.spending.last
        }

        @MainActor func start(_ work: AgentWork) async throws {
            _ = try await session.startJob(work, budget: budget, in: film)
        }
    }

    private func open(_ project: ProductionProject, session: StudioSession, dollars: Double = 50) throws -> Studio {
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { URL(fileURLWithPath: String(bytes: $0, encoding: .utf8) ?? "") }
        session.enterProduction(project)
        session.agentBudgets.open(computeReadable: true)
        let film = StudioConnector.id(for: project.directory.path)
        let budget = try session.agentBudgets.ask(film: film, named: "Film", app: nil, task: "Work", dollars: dollars)
        try session.agentBudgets.approve(budget.id)
        return Studio(session: session, film: film, budget: budget.id)
    }

    // MARK: Voice

    /// A lab that answers each request with the next status, and with a second of sound when that is 200.
    private actor VoiceLab: HTTPTransport {
        private var statuses: [Int]
        private(set) var requests = 0

        init(_ statuses: [Int]) {
            self.statuses = statuses
        }

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            requests += 1
            let status = statuses.removeFirst()
            guard status == 200 else { return HTTPResponse(status: status, body: Data("{}".utf8)) }
            let sound = VoiceCastingTests.makeWAV(amplitude: 0.25).base64EncodedString()
            return HTTPResponse(status: 200, body: JSONValue.object([
                "model": .string("gemini-3.8-flash-tts"),
                "output_audio": .object([
                    "type": .string("audio"), "mime_type": .string("audio/wav"), "data": .string(sound),
                ]),
            ]).pythonDumpsData())
        }
    }

    /// xAI answers a line with the sound itself.
    private actor GrokLab: HTTPTransport {
        private(set) var requests = 0

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            requests += 1
            return HTTPResponse(status: 200, body: VoiceCastingTests.makeWAV(amplitude: 0.25))
        }
    }

    @Test func aVoiceLineWaitsForTheFilmsAnswerThenPaysForItsLengthAndForAnythingUnclear() async throws {
        var project = try ProductionProject.create(at: temporaryTestDirectory())
        var scout = project.newAsset(name: "Scout", role: .character)
        scout.voiceCasting = CharacterVoiceCasting(lines: ["Who goes there?"])
        try project.storeAsset(scout)
        try project.setChosenVoice(VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date()), for: scout.id)
        let session = makeTestSession(secrets: MemorySecretStore(["google": "k"]))
        let lab = VoiceLab([200, 402, 500])
        session.filmAccounts.web = lab
        let studio = try open(project, session: session)
        let line = AgentWork(kind: .voice, at: "world/\(scout.id.uuidString)", lines: ["Coast is clear."])

        var asked = 0
        session.filmSharing.present = { _ in asked += 1; return true }
        let refusal = await #expect(throws: StudioError.self) { try await studio.start(line) }
        #expect(refusal?.localizedDescription.contains("ask the director") == true)
        #expect(studio.spending == nil)
        #expect(await lab.requests == 0)
        try #require(await eventually { session.filmSharing[project.id] != nil })
        #expect(asked == 1)

        try await studio.start(line)
        try #require(await eventually { !session.busy })
        let spoken = try #require(studio.spending)
        #expect(spoken.problem == nil)
        let cost = try #require(spoken.cost)
        #expect(cost > 0 && cost < spoken.most / 10)
        let casting = session.production?.assets.first { $0.id == scout.id }?.voiceCasting
        #expect(casting?.recordings.map(\.id) == [spoken.id])
        #expect(casting?.lines == ["Who goes there?"])

        // A lab that refuses the account made no sound. After any other failure it may have charged.
        try await studio.start(line)
        try #require(await eventually { !session.busy })
        #expect(studio.spending?.cost == 0)
        try await studio.start(line)
        try #require(await eventually { !session.busy })
        #expect(studio.spending?.cost == studio.spending?.most)
        #expect(studio.spending?.problem != nil)
    }

    @Test func aGrokLineKeepsTheCharactersDirectionAndRefusesOneFromTheApp() async throws {
        var project = try ProductionProject.create(at: temporaryTestDirectory())
        var scout = project.newAsset(name: "Scout", role: .character)
        scout.voiceCasting = CharacterVoiceCasting(lines: ["Who goes there?"], direction: "Whispered.")
        try project.storeAsset(scout)
        try project.setChosenVoice(VoiceChoice(provider: .grok, voiceID: "eve", chosenAt: Date()), for: scout.id)
        let session = makeTestSession(secrets: MemorySecretStore(["xai": "k"]))
        let lab = GrokLab()
        session.filmAccounts.web = lab
        session.filmSharing[project.id] = true
        let studio = try open(project, session: session)
        let at = "world/\(scout.id.uuidString)"

        let refusal = await #expect(throws: StudioError.self) {
            try await studio.start(AgentWork(kind: .voice, at: at, direction: "Shouted."))
        }
        #expect(refusal?.localizedDescription.contains("no written direction") == true)
        #expect(studio.spending == nil)
        #expect(await lab.requests == 0)

        try await studio.start(AgentWork(kind: .voice, at: at))
        try #require(await eventually { !session.busy })
        #expect(studio.spending?.problem == nil)
        #expect(studio.spending?.cost == studio.spending?.most)
        let casting = session.production?.assets.first { $0.id == scout.id }?.voiceCasting
        // The recording says nothing was directed, and the character keeps the direction for other voices.
        #expect(casting?.recordings.map(\.direction) == [""])
        #expect(casting?.direction == "Whispered.")
    }

    // MARK: Pictures

    @Test func aPictureIsOneJobUnderTheNameTheAgentGot() async throws {
        let session = makeTestSession()
        // The worker sends no picture back, so the batch fails after it ran.
        let wire = try AgentRunPodWire(route: .h3Image, movie: [], executionMS: 36000)
        session.gpu.provider = RunPodProvider(key: "rpa_agent", transport: wire)
        session.filmAccounts.web = wire
        session.compute.presentLicenceNotice = { _ in true }
        _ = await session.gpu.reviewLicence(for: .h3Image)
        let studio = try open(ProductionProject.create(at: temporaryTestDirectory()), session: session)
        await #expect(throws: StudioError.self) {
            try await studio.start(AgentWork(kind: .picture, prompt: "A pier at dusk.", shape: "5:1"))
        }
        #expect(studio.spending == nil)

        try await studio.start(AgentWork(kind: .picture, prompt: "A pier at dusk.", shape: "16:9", count: 4))
        try #require(await eventually { !session.busy })
        #expect(await wire.runs == 1)
        let batch = try #require(studio.spending)
        #expect(session.compute.jobs.records.map(\.id) == [batch.id])
        #expect(try abs(#require(batch.cost) - 0.025) < 0.000001)
        #expect(batch.problem != nil)
    }

    // MARK: RefPack

    @Test func aRefPackNeedsTheEndpointYesAndHoldsItsLongestBuild() async throws {
        var project = try ProductionProject.create(at: temporaryTestDirectory())
        var pier = project.newAsset(name: "Pier", role: .location)
        pier.description = "An empty pier."
        try project.storeAsset(pier)
        let picture = temporaryTestDirectory().appendingPathExtension("heic")
        try FileManager.default.copyItem(at: MediaFixtures.rotatedHEIC, to: picture)
        try project.addPictures([picture], cuts: [:], to: pier.id)
        let session = makeTestSession()
        // The worker's answer lists no files, so the build fails after it ran.
        let wire = try AgentRunPodWire(
            route: .h3Encoder,
            movie: [.object(["stats": .object(["gpu": .string("card")])])],
            executionMS: 36000
        )
        session.gpu.provider = RunPodProvider(key: "rpa_agent", transport: wire)
        session.compute.presentLicenceNotice = { _ in true }
        _ = await session.gpu.reviewLicence(
            for: .referenceBuild, model: session.gpu.modelTable.nativeRecipeRow(.minimaxH3)
        )
        let studio = try open(project, session: session)
        let work = AgentWork(kind: .refpack, at: "world/\(pier.id.uuidString)")

        var asked = 0
        session.compute.presentRefPackEndpointNotice = { asked += 1; return true }
        let refusal = await #expect(throws: StudioError.self) { try await studio.start(work) }
        #expect(refusal?.localizedDescription.contains("endpoint") == true)
        try #require(await eventually { session.gpu.mayUseRefPackEndpoint })
        #expect(studio.spending == nil)
        #expect(await wire.runs == 0)

        try await studio.start(work)
        #expect(try await studio.spending?.most == (session.gpu.refPackBuildPrice())?.maximumExecutionCost)
        try #require(await eventually { !session.busy })
        #expect(asked == 1)
        #expect(await wire.runs == 1)
        // 36 seconds at $2.50 an hour.
        #expect(try abs(#require(studio.spending?.cost) - 0.025) < 0.000001)
        #expect(studio.spending?.problem != nil)
    }

    // MARK: Training

    @Test func trainingHoldsItsRentalLimitUntilRunPodConfirmsTheStop() async throws {
        let session = makeTestSession()
        let transport = UnreachableAgentTransport(failFirstStop: true, agentAvailable: true, inferenceReady: true)
        let workspace = makeWorkspace(
            WatchdogAgentTransport(transport, watchdogPodKey: true), session.preferences
        )
        try workspace.configure(runpodKey: "rpa_agent", hubToken: "", imageName: "")
        workspace.chooseTrainingModel(ungatedModel)
        workspace.chooseStorage("")
        session.gpu = workspace
        let set = try await StudioProject.open(at: captionedUploadProject().directory)
        session.project = set
        workspace.projectFolder = set.directory
        workspace.datasetItemCount = set.images.count
        workspace.trainsFromPublishedDataset = false
        workspace.trainingModelChosen = true
        workspace.budget = 7
        workspace.runBudget = 3
        let studio = try open(ProductionProject.create(at: temporaryTestDirectory()), session: session)

        try await studio.start(AgentWork(kind: .training))
        let hold = try #require(studio.spending)
        try #require(await eventually { !session.busy })
        #expect(studio.spending?.problem == nil)
        #expect(workspace.isTraining)
        #expect(workspace.saved?.budget == hold.most)
        #expect(workspace.runBudget == 3)
        #expect(studio.spending?.cost == nil)

        // RunPod did not answer the first stop, so the GPU may still bill.
        await workspace.stopEverything(discardingPendingResult: true)
        #expect(studio.spending?.cost == nil)
        await workspace.stopEverything(discardingPendingResult: true)
        #expect(workspace.pod?.status == "EXITED")
        #expect(try #require(studio.spending?.cost) <= hold.most)
    }
}
