@testable import ConceptStudio
import Foundation
import Testing

@Suite("Pod image refusal and TensorBoard sign-in")
struct PodImageAndTensorBoardTests {
    static let ownImage = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.7.1-20261202"

    @MainActor @Test(arguments: [
        (ownImage, true),
        ("", true),
        ("docker.io/someone/pytorch:latest", false),
        ("ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.7.1 ; curl", false),
    ])
    func aRestoredCloudGPUGetsAnAgentOnlyWithThisAppsImage(_ image: String, _ connects: Bool) throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let saved = SavedPod(
            pod: RentedPod(id: "test", status: "RUNNING", cost: 2.69, gpu: .init(count: 1), image: image),
            started: Date(), hourlyRate: 2.69, budget: 20, trainer: "aitoolkit", runID: "",
            runpodKey: SavedPod.fingerprint("test")
        )
        try preferences.set(JSONEncoder().encode(saved), forKey: GPUWorkspace.activePodKey)
        let workspace = makeWorkspace(
            UnreachableAgentTransport(agentAvailable: true), preferences, readAgentToken: { _ in "token" }
        )
        try workspace.configure(runpodKey: "test", hubToken: "", imageName: "test")
        #expect(workspace.pod?.id == "test")
        #expect((workspace.agent != nil) == connects)
        #expect((workspace.tensorBoardURL != nil) == connects)
        #expect((workspace.captionEndpoint != nil) == connects)
        #expect(workspace.podImageRefused == !connects)
        if !connects { #expect(workspace.message == GPUWorkspace.refusedPodImageMessage) }
    }

    @MainActor @Test
    func aForeignImageReportedLaterRevokesWorkAlreadyHoldingTheAgent() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let pod = RentedPod(id: "test", status: "RUNNING", cost: 2.69, gpu: .init(count: 1), image: Self.ownImage)
        let transport = GPUTransport()
        let bytes = Data("test".utf8)
        let downloader = FakeDownloader(["output.safetensors": bytes])
        let workspace = makeWorkspace(transport, preferences, downloader: downloader, readAgentToken: { _ in "token" })
        workspace.provider = RunPodProvider(key: "test", transport: transport)
        workspace.pod = pod
        workspace.restoreAgentToken(podID: pod.id)
        workspace.connectAgent(pod)
        let agent = try #require(workspace.agent)
        let uploader = try #require(workspace.uploader as? RecordingUploader)
        let directory = temporaryTestDirectory("pod-image-refusal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("input.png")
        try bytes.write(to: file)
        let output = directory.appendingPathComponent("output.safetensors")
        try await agent.start("trainer-aitoolkit", gpus: [0], params: [:])
        try await agent.upload(name: "guard-test", fileName: "input.png", from: file, size: Int64(bytes.count))
        try await agent.download(runID: "guard-test", path: "output.safetensors", to: output)

        let revision = workspace.agentStartRevision
        let inFlight = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        workspace.operationTask = inFlight
        var foreign = pod
        foreign.image = "docker.io/someone/pytorch:latest"
        workspace.recordVerifiedProviderPod(foreign, keyFingerprint: SavedPod.fingerprint("test"))
        #expect(workspace.agent == nil)
        #expect(workspace.tensorBoardURL == nil)
        #expect(workspace.captionEndpoint == nil)
        #expect(inFlight.isCancelled)
        #expect(workspace.agentStartRevision != revision)
        #expect(throws: CancellationError.self) { try workspace.requireCurrentAgentStart(revision) }
        await #expect(throws: CancellationError.self) {
            try await agent.start("trainer-aitoolkit", gpus: [0], params: [:])
        }
        await #expect(throws: CancellationError.self) {
            try await agent.upload(name: "guard-test", fileName: "input.png", from: file, size: Int64(bytes.count))
        }
        await #expect(throws: CancellationError.self) {
            try await agent.download(runID: "guard-test", path: "output.safetensors", to: output)
        }
        let forwardedStarts = await transport.requests.filter {
            $0.url?.path() == "/services/trainer-aitoolkit/start" && $0.httpMethod == "POST"
        }
        #expect(forwardedStarts.count == 1)
        #expect(await uploader.requests.count == 1)
        #expect(await downloader.requests.count == 1)
    }

    @MainActor @Test
    func serviceTransportKeepsItsPodCheckAfterRefusingRedirects() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = UnreachableAgentTransport(agentAvailable: true)
        let workspace = makeWorkspace(transport, preferences)
        let pod = RentedPod(
            id: "test", status: "RUNNING", cost: 2.69, gpu: .init(count: 1),
            image: "docker.io/someone/pytorch:latest"
        )
        workspace.pod = pod
        workspace.connectAgent(pod)
        #expect(workspace.podImageRefused)

        let refusing = workspace.serviceTransport(transport).refusingRedirects()
        let request = try URLRequest(url: #require(URL(string: "https://pod.example/services")))
        await #expect(throws: StudioError.self) { try await refusing.send(request) }
        #expect(await transport.agentRequests.isEmpty)
    }

    @Test
    func anUnreportedImageIsNotRefused() {
        #expect(!GPUWorkspace.refusesPodImage(nil))
        #expect(!GPUWorkspace.refusesPodImage(""))
    }

    @MainActor @Test
    func aRefusedPodCanStillBeStoppedAndRemovedThroughTheProvider() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let transport = UnreachableAgentTransport(agentAvailable: true)
        let workspace = makeWorkspace(transport, preferences)
        workspace.provider = RunPodProvider(key: "test", transport: transport)
        let pod = RentedPod(
            id: "test", status: "RUNNING", cost: 2.69, gpu: .init(count: 1),
            image: "docker.io/someone/pytorch:latest"
        )
        workspace.pod = pod
        workspace.connectAgent(pod)
        #expect(workspace.podImageRefused)

        await workspace.stopEverything()
        #expect(workspace.pod?.isRunning == false)
        #expect(await transport.stoppedPods == ["test"])
        await workspace.terminate()
        #expect(workspace.pod == nil)
        #expect(await transport.agentRequests.isEmpty)
    }

    @Test
    func theSessionHandshakeSitsBesideTensorBoard() throws {
        let tensorBoard = try #require(URL(string: "https://abc-8800.proxy.runpod.net/tensorboard/"))
        #expect(TensorBoardSession.sessionURL(for: tensorBoard).absoluteString
            == "https://abc-8800.proxy.runpod.net/tensorboard-session")
    }

    @Test
    func theAgentsReplyBecomesACookieForTensorBoardOnly() throws {
        let tensorBoard = try #require(URL(string: "https://abc-8800.proxy.runpod.net/tensorboard/"))
        let header = "podagent_tensorboard=v1.abc; HttpOnly; Max-Age=43200; Path=/tensorboard; SameSite=strict; Secure"
        let now = Date()
        let cookie = try TensorBoardSession.cookie(from: header, for: TensorBoardSession.sessionURL(for: tensorBoard))
        #expect(cookie.name == "podagent_tensorboard" && cookie.value == "v1.abc")
        #expect(cookie.domain == "abc-8800.proxy.runpod.net" && cookie.path == "/tensorboard")
        #expect(cookie.isSecure && cookie.isHTTPOnly && cookie.sameSitePolicy == .sameSiteStrict)
        let expires = try #require(cookie.expiresDate)
        #expect(abs(expires.timeIntervalSince(now) - 43200) < 2)
    }
}
