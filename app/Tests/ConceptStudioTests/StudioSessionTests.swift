import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

private actor ImageChoiceTransport: HTTPTransport {
    private var stopped = false
    private var podName: String?
    private(set) var createdTemplates: [String] = []

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let url = try #require(request.url)
        let body: String
        if url.host() != "api.runpod.io" {
            body = #"{"services":[]}"#
        } else if url.path().contains("catalog/gpus") {
            body = #"{"gpus":[{"id":"test","name":"Test GPU","memory":96,"secure":true,"#
                + #""price":{"secure":1},"maxCount":{"secure":4},"#
                + #""dataCenters":[{"id":"test","availability":"HIGH"}]}]}"#
        } else if url.path().hasSuffix("network-volumes") {
            body = #"{"networkVolumes":[{"id":"test","name":"Data","size":100,"dataCenter":"test"}]}"#
        } else if url.path().contains("account/secrets") {
            // Credentials are stored as account secrets before the pod is created (POD-SPEC §1).
            body = request.httpMethod == "GET" ? #"{"secrets":[]}"# : #"{"id":"secret","name":"secret"}"#
        } else if url.path() == "/v2/pods", request.httpMethod == "GET" {
            let records = podName == nil ? "" : pod
            body = "{\"pods\":[\(records)],\"pagination\":{\"hasNextPage\":false}}"
        } else {
            if url.path() == "/v2/pods", request.httpMethod == "POST" {
                let payload = try JSONValue(parsing: #require(request.httpBody)).objectValue
                podName = payload?["name"]?.stringValue
                try createdTemplates.append(#require(payload?["templateId"]?.stringValue))
            }
            if url.path().hasSuffix("action") { stopped = true }
            body = pod
        }
        return HTTPResponse(status: 200, body: Data(body.utf8))
    }

    private var pod: String {
        let name = podName.map { JSONValue.string($0).pythonDumps() } ?? "null"
        return "{\"id\":\"test\",\"name\":\(name),\"status\":\"\(stopped ? "EXITED" : "RUNNING")\","
            + "\"cost\":1,\"cloud\":\"SECURE\",\"gpu\":{\"count\":1,\"id\":\"test\"}}"
    }
}

@Suite("studio offline actions")
@MainActor
struct StudioSessionTests {
    @Test(
        arguments: [nil, "", " \n\t", "ghcr.io/example/custom-{trainer}:chosen"] as [String?],
        ["aitoolkit", "ltx", "musubi"]
    )
    func staleSavedTrainingImageIsIgnoredInFavorOfVettedDefault(saved: String?, trainer: String) async throws {
        let suite = "StudioSessionTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        if let saved { preferences.set(saved, forKey: "podImage") }
        let session = makeTestSession(preferences: preferences)
        let transport = ImageChoiceTransport()
        session.gpu = GPUWorkspace(
            demoMode: false, transport: transport, preferences: preferences, secrets: MemorySecretStore()
        )
        try session.gpu.configure(runpodKey: "fake", hubToken: "fake", imageName: saved ?? "")
        session.gpu.trainer = trainer
        await session.gpu.refreshOffers()
        await session.gpu.rent()
        let expected = try PodTemplates.id(trainer: trainer, captioning: false)
        #expect(await transport.createdTemplates == [expected])
        #expect(session.podImageName.isEmpty)
        #expect(preferences.string(forKey: "podImage") == nil)
        #expect(session.advancedAccountOverrides.allSatisfy { !$0.contains("Training image") })
        await session.gpu.stopEverything()
    }

    @Test(arguments: [(true, false), (false, true), (false, false)])
    func captionServerRentalsTakeTheCaptioningImage(fromCaptioning: Bool, keepCaptionModel: Bool) async throws {
        let suite = "StudioSessionTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        let transport = ImageChoiceTransport()
        session.gpu = GPUWorkspace(
            demoMode: false, transport: transport, preferences: preferences, secrets: MemorySecretStore()
        )
        try session.gpu.configure(runpodKey: "fake", hubToken: "fake", imageName: "")
        session.gpu.trainer = "musubi"
        session.gpu.rentsCaptionServer = fromCaptioning
        session.gpu.keepCaptionServer = keepCaptionModel
        await session.gpu.refreshOffers()
        await session.gpu.rent()
        let expected = fromCaptioning || keepCaptionModel ? "3d94upgm8m" : "46xgozw8p8"
        #expect(await transport.createdTemplates == [expected])
        #expect(session.gpu.rentsCaptionServer == fromCaptioning)
        #expect(try session.gpu.podTemplateID == expected)
        await session.gpu.stopEverything()

        session.gpu.updateServiceState([AgentService(
            name: "vllm", state: "idle", groupAlive: false, runID: nil, available: false
        )])
        #expect(!session.gpu.captionServerInstalled)
        session.gpu.updateServiceState([AgentService(name: "vllm", state: "idle", groupAlive: false, available: true)])
        #expect(session.gpu.captionServerInstalled)
    }

    @Test func vettedPodImageValidationAllowsOnlyOfficialPrefix() {
        #expect(StudioSession.isVettedPodImage(
            "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.6.0-20261130"
        ))
        #expect(StudioSession.isVettedPodImage(
            "ghcr.io/rationallyprime/concept-captioner-pod-ltx:v0.6.0-captioning"
        ))
        #expect(!StudioSession.isVettedPodImage(nil))
        #expect(!StudioSession.isVettedPodImage(""))
        #expect(!StudioSession.isVettedPodImage("ghcr.io/example/custom-aitoolkit:v1"))
        #expect(!StudioSession.isVettedPodImage("ghcr.io/rationallyprime/concept-captioner-pod-evil/sub:v1"))
        #expect(!StudioSession.isVettedPodImage("ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v1 extra"))
    }

    @Test func startupDiscoversTrainingGPUWithoutSavedMetadata() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: prefs, secrets: MemorySecretStore(["runpod": "key"]))
        let transport = UnreachableAgentTransport(agentAvailable: true)
        await transport
            .list([#"{"id":"test","name":"ConceptStudio-training","status":"RUNNING","cost":1,"gpu":{"count":1}}"#])
        session.gpu = makeWorkspace(transport, prefs)
        session.restoreStartupComputer()
        try await waitUntil { session.gpu.hasRunningPod }
        #expect(session.gpu.pod?.id == "test")
        #expect(session.compute.store.records.training?.runpodKey == SavedPod.fingerprint("key"))
        session.gpu.monitorTask?.cancel()
    }

    @Test func demoCompletesNineScreensWithoutCredentials() async throws {
        let session = makeTestSession()
        session.useDemo()
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(session.demoMode)
        #expect(session.project?.images.count == DemoProject.preparedCaptions.count)
        let directory = try #require(session.project?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        session.datasetCritique()
        await session.task?.value
        #expect(session.datasetAdvice?.summary.isEmpty == false)
        let pendingMappings = session.unmappedCount
        session.proposeMappings()
        await session.task?.value
        #expect(session.mappingProposals.count == pendingMappings)
        for (id, mapping) in session.mappingProposals {
            session.confirmMapping(id: id, mapping: mapping)
        }
        session.caption()
        await session.task?.value
        #expect(session.project?.images.allSatisfy { $0.status == .written } == true)
        let id = try #require(session.project?.images.first?.id)
        session.saveCaption(id: id, text: "NORA7 final user caption.", final: true)
        await session.editTask?.value
        session.compare(id: id, model: "another-model", kind: "openai")
        await session.task?.value
        #expect(!session.comparison.isEmpty)
        #expect(session.project?.images.first?.caption == "NORA7 final user caption.")
        session.caption(only: [id], overwrite: true)
        await session.task?.value
        #expect(session.project?.images.first?.isFinal == true)
        session.publish()
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(session.message.contains("No upload"))
        session.configureGPU()
        await session.gpu.refreshOffers()
        session.gpu.gpuCount = 2
        await session.gpu.rent()
        #expect(session.gpu.hasRunningPod)
        #expect(session.gpu.triggerWords == "NORA7")
        #expect(session.gpu.profile == "flux-image")
        await session.gpu.train(datasetRepo: session.repoID)
        #expect(!session.gpu.runID.isEmpty)
        #expect(session.demoComputeStep == .monitor)
        for _ in 0 ..< 10 {
            await session.gpu.refresh()
        }
        #expect(!session.gpu.points.isEmpty)
        #expect(session.gpu.trainingState == "exited")
        for _ in 0 ..< 8 {
            session.next()
        }
        #expect(session.step == .monitor)
        await session.closeProject()
        #expect(session.project == nil)
        #expect(!session.gpu.hasRunningPod)
    }

    @Test func demoComputeAndStopPreserveAWaitingProductionTake() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = MemorySecretStore()
        let session = makeTestSession(preferences: preferences.defaults, secrets: secrets)
        let fixture = try ExecutionFixture()
        defer { fixture.clean() }
        let take = fixture.take()
        let jobs = session.compute.jobs
        jobs.makeBookmark = fixture.jobs.makeBookmark
        jobs.resolveBookmark = fixture.jobs.resolveBookmark
        try jobs.enqueueTakes([take], sceneID: fixture.scene, in: fixture.project, budget: 2)
        let queued = jobs.records
        let real = session.gpu

        session.useDemo()
        await session.task?.value
        try #require(session.demoMode && session.gpu.demoMode)
        session.stopImageAnalysis()
        let startupReads = secrets.readAccounts
        defer { try? FileManager.default.removeItem(at: session.demoDirectory) }
        let demo = session.gpu
        await demo.refreshOffers()
        session.workspace = .compute
        let controls = ShotControls(session: session)
        defer { controls.close() }
        try await controls.requireText("Choose a cloud GPU")
        #expect(!controls.containsText("Every project"))
        #expect(!controls.containsText("1 job waiting"))
        try await controls.press("Demo GPU · Not rented")
        #expect(session.workspace == .training && session.step == .pods)
        await demo.rent()
        try #require(demo.hasRunningPod)
        try await controls.press("Stop everything")
        try #require(await eventually {
            !demo.hasRunningPod && !demo.isStopping && demo.message == "Demo GPU stopped. No charges."
        })
        #expect(session.errorMessage == nil)
        #expect(secrets.readAccounts == startupReads)
        #expect(jobs.records == queued)
        #expect(try fixture.read(take).execution.state == .waiting)
        await session.closeProject()
        #expect(session.gpu === real)
        #expect(jobs.records == queued)

        // The ordinary stop action after leaving the demo still removes the queued take.
        await session.stopEverything()
        #expect(jobs.records.first?.state == .failed)
        #expect(try fixture.read(take).execution.failure == TakeExecution.StopReason.removed.rawValue)
    }

    @Test func cancellationSettlesBeforeProjectClose() async throws {
        let session = makeTestSession()
        session.useDemo()
        await session.task?.value
        let directory = try #require(session.project?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        session.caption()
        await session.closeProject()
        #expect(!session.busy)
        #expect(session.task == nil)
        #expect(session.project == nil)
    }

    @Test func closingDemoCannotStopOrDetachARealWorkspace() async throws {
        let suite = "StudioSessionTests." + UUID().uuidString
        let preferences = try #require(UserDefaults(suiteName: suite))
        defer { preferences.removePersistentDomain(forName: suite) }
        let demoDirectory = temporaryTestDirectory("crossed-demo-workspace")
        defer { try? FileManager.default.removeItem(at: demoDirectory) }
        let session = StudioSession(
            preferences: preferences, secrets: MemorySecretStore(), demoDirectory: demoDirectory,
            computeURL: temporaryTestDirectory().appendingPathComponent("compute.json")
        )
        let transport = ImageChoiceTransport()
        let realWorkspace = GPUWorkspace(
            demoMode: false, transport: transport, preferences: preferences, secrets: MemorySecretStore()
        )
        defer { Task { await realWorkspace.stopEverything() } }
        session.gpu = realWorkspace
        try realWorkspace.configure(runpodKey: "fake", hubToken: "fake", imageName: "test")
        await realWorkspace.refreshOffers()
        await realWorkspace.rent()
        #expect(realWorkspace.hasRunningPod)

        session.project = try await DemoProject.create(at: demoDirectory)
        session.gpu.projectFolder = demoDirectory
        session.demoMode = true
        await session.stopEverything()
        #expect(realWorkspace.hasRunningPod)
        await session.closeProject()

        #expect(!session.demoMode)
        #expect(session.project == nil)
        #expect(session.gpu === realWorkspace)
        #expect(realWorkspace.hasRunningPod)
        #expect(realWorkspace.projectFolder == nil)
        await realWorkspace.stopEverything()
    }

    @Test func publishingAnEmptyProjectReportsWhyInsteadOfCancelling() async throws {
        let session = makeTestSession()
        var project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        project.images = []
        session.project = project
        session.publish()
        await session.task?.value
        #expect(session.errorMessage?.contains("Import images or clips before publishing") == true)
        #expect(session.message.isEmpty)
    }

    @Test func latePublishProgressCannotReplaceOutcomeOrCrossProjects() async throws {
        let session = makeTestSession()
        let first = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: first.directory) }
        let second = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: second.directory) }
        let publication = UUID()
        session.project = first
        session.activePublishID = publication
        session.message = "Dataset published. https://example.test/commit"
        session.activePublishID = nil
        session.receivePublishProgress("committing: late.json", id: publication, projectDirectory: first.directory)
        #expect(session.message == "Dataset published. https://example.test/commit")

        session.activePublishID = publication
        session.project = second
        session.message = "Second project is ready."
        session.receivePublishProgress("committing: stale.json", id: publication, projectDirectory: first.directory)
        #expect(session.message == "Second project is ready.")
    }

    @Test func ownedPodCaptionKeyIsTrustedWithoutEnteringTheJob() async throws {
        let session = makeTestSession()
        session.useDemo()
        await session.task?.value
        let directory = try #require(session.project?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        await session.gpu.refreshOffers()
        await session.gpu.rent()
        session.usePodCaptionServer()
        await session.task?.value
        #expect(session.errorMessage == nil)
        #expect(session.usingPodCaptioner)
        // Keep the fake GPU backend; inspect real resolver construction without sending HTTP or reading Keychain.
        session.demoMode = false
        let endpoint = try session.endpoint()
        let client = try #require(endpoint.client as? OpenAICompatibleClient)
        #expect(client.apiKey == session.gpu.agentToken)
        #expect(client.baseURL == session.gpu.captionEndpoint)
        let job = try session.jobForCaptioning()
        // The rented computer's caption URL is temporary, so job.yaml never stores it.
        let podURL = try #require(session.gpu.captionEndpoint?.absoluteString)
        #expect(job.endpoints?.captioner.baseURL == nil)
        #expect(!job.jsonValue.pythonDumps().contains(podURL))
        #expect(!job.jsonValue.pythonDumps().contains(session.gpu.agentToken))
        await session.gpu.stopEverything()
        #expect(throws: StudioError.self) { try session.endpoint() }
        await session.closeProject()
    }

    @Test func sharedRequestSettingsAndThinkingSurvivePreparation() async throws {
        let session = makeTestSession()
        session.project = try await makeDemoProject()
        let directory = try #require(session.project?.directory)
        defer { try? FileManager.default.removeItem(at: directory) }
        session.project?.job.endpoints = try Endpoints(captioner: EndpointSpec(
            kind: "openrouter",
            model: "m",
            settings: ["temperature": .double(0.2)]
        ))
        session.modelThinking = .low
        session.criticThinking = .high
        let job = try session.jobForCaptioning()
        #expect(job.endpoints?.captioner.settings["temperature"] == .double(0.2))
        #expect(job.captionerThinking == .low)
        #expect(job.criticThinking == .high)
        session.project?.job.skill = "/unselected/skill"
        #expect(throws: StudioError.self) { try session.selectedSkill() }
    }
}
