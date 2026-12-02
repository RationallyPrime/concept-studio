@testable import ConceptStudio
import Foundation
import Testing

@Suite("Pod image refusal and TensorBoard sign-in")
struct PodImageAndTensorBoardTests {
    static let ownImage = "ghcr.io/rationallyprime/concept-captioner-pod-aitoolkit:v0.7.1-20261202"

    @MainActor @Test(arguments: [
        (ownImage, true),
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
        #expect(workspace.podImageRefused == !connects)
        if !connects { #expect(workspace.message == GPUWorkspace.refusedPodImageMessage) }
    }

    @MainActor @Test
    func aForeignImageReportedLaterRevokesWorkAlreadyHoldingTheAgent() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let pod = RentedPod(id: "test", status: "RUNNING", cost: 2.69, gpu: .init(count: 1), image: Self.ownImage)
        let saved = SavedPod(
            pod: pod, started: Date(), hourlyRate: 2.69, budget: 20, trainer: "aitoolkit", runID: "",
            runpodKey: SavedPod.fingerprint("test")
        )
        try preferences.set(JSONEncoder().encode(saved), forKey: GPUWorkspace.activePodKey)
        let workspace = makeWorkspace(
            UnreachableAgentTransport(agentAvailable: true), preferences, readAgentToken: { _ in "token" }
        )
        try workspace.configure(runpodKey: "test", hubToken: "", imageName: "test")
        #expect(workspace.agent != nil)
        let revision = workspace.agentStartRevision
        let inFlight = Task<Void, Never> { try? await Task.sleep(for: .seconds(60)) }
        workspace.operationTask = inFlight
        var foreign = pod
        foreign.image = "docker.io/someone/pytorch:latest"
        workspace.recordVerifiedProviderPod(foreign, keyFingerprint: SavedPod.fingerprint("test"))
        #expect(workspace.agent == nil)
        #expect(inFlight.isCancelled)
        #expect(workspace.agentStartRevision != revision)
        #expect(throws: CancellationError.self) { try workspace.requireCurrentAgentStart(revision) }
    }

    @Test
    func anUnreportedImageIsNotRefused() {
        #expect(!GPUWorkspace.refusesPodImage(nil))
        #expect(!GPUWorkspace.refusesPodImage(""))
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
        let reply = Data("""
        {"cookie":"podagent_tensorboard","value":"v1.abc","path":"/tensorboard","max_age_s":43200,
         "expires_at":"2026-12-03T10:00:00Z","secure":true,"http_only":true,"same_site":"strict",
         "url":"/tensorboard/"}
        """.utf8)
        let now = Date(timeIntervalSince1970: 1_000_000)
        let cookie = try TensorBoardSession.cookie(from: reply, for: tensorBoard, now: now)
        #expect(cookie.name == "podagent_tensorboard" && cookie.value == "v1.abc")
        #expect(cookie.domain == "abc-8800.proxy.runpod.net" && cookie.path == "/tensorboard")
        #expect(cookie.isSecure)
        #expect(cookie.expiresDate == now.addingTimeInterval(43200))
    }
}
