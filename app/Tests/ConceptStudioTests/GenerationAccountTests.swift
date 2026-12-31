import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

@MainActor private final class GenerationTransport: HTTPTransport {
    var onModelCheck: (() -> Void)?
    private(set) var calls: [String] = []

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url?.path ?? ""
        calls.append((request.httpMethod ?? "GET") + " " + path)
        switch path {
        case "/api/whoami-v2":
            return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
        case _ where path.hasSuffix("/inventory.json"):
            onModelCheck?()
            return HTTPResponse(status: 200)
        case "/v2/catalog/gpus":
            return HTTPResponse(
                status: 200,
                body: Data(#"{"gpus":[{"pool":"BLACKWELL_96","price":{"serverless":2}}]}"#.utf8)
            )
        case "/v2/account/secrets" where request.httpMethod == "GET":
            return HTTPResponse(status: 200, body: Data(#"{"secrets":[]}"#.utf8))
        default:
            throw URLError(.unsupportedURL)
        }
    }
}

@MainActor @Suite("Serverless generation account")
struct GenerationAccountTests {
    @Test(arguments: [true, false])
    func changingAccountsChecksAgainBeforeSubmitting(beforeFirstLayout: Bool) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = HuggingFaceTestSecrets()
        let session = StudioSession(
            preferences: preferences.defaults, huggingFace: huggingFaceTestConnection(
                secrets,
                HuggingFaceAuthFixture()
            ),
            secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        let requests = GenerationTransport()
        session.gpu.provider = RunPodProvider(key: "first", transport: requests)
        try secrets.save("first-read", account: session.gpu.renderTokenKey)
        session.gpuKeysLoadedFor = session.gpu
        if beforeFirstLayout { session.gpu.provider = nil }
        var submitted: [String] = []
        let sheet = try ShotControls(
            content: ServerlessRenderSheet(
                session: session, project: ProductionProject.create(at: root), draft: nil,
                renderRepos: .constant(""), transport: FilmAccountFixture(),
                onCancel: {}, onSubmit: { token, _, _ in submitted.append(token) }
            ),
            size: CGSize(width: 580, height: 680)
        )
        defer { sheet.close() }
        let title = "Render one take"
        if !beforeFirstLayout {
            try await waitUntil { sheet.find(title, control: true)?.isAccessibilityEnabled?() == true }
            try await sheet.press(title)
            #expect(submitted == ["first-read"])
            submitted.removeAll()
            session.gpu.provider = nil
        }
        try await waitUntil { sheet.find(title, control: true)?.isAccessibilityEnabled?() == false }
        session.gpu.provider = RunPodProvider(key: "second", transport: requests)
        try secrets.save("second-read", account: session.gpu.renderTokenKey)
        try await waitUntil { sheet.find(title, control: true)?.isAccessibilityEnabled?() == true }
        #expect(submitted.isEmpty)
        try await sheet.press(title)
        #expect(submitted == ["second-read"])
        try secrets.save("changed", account: session.gpu.renderTokenKey)
        try await sheet.press(title)
        try await waitUntil {
            sheet.containsText("Nothing was sent. Press Render one take to continue.")
                && session.filmSetup(for: .fl2va).states[.readToken] == .met
                && session.checkedRenderToken(for: .fl2va, privateInputs: true) == "changed"
        }
        #expect(!sheet
            .containsText("Your saved connection changed. Nothing was sent. Check setup before rendering again."))
        #expect(submitted == ["second-read"])
        try await sheet.press(title)
        #expect(submitted == ["second-read", "changed"])
        #expect(requests.calls.isEmpty)
    }

    @Test(arguments: [true, false])
    func replacementDuringAccessCheckOrBeforeSubmissionCannotWriteAnotherAccountsSecret(
        duringAccess: Bool
    ) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = MemorySecretStore()
        let session = StudioSession(
            preferences: preferences.defaults, secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        let project = try ProductionProject.create(at: root)
        let hub = GenerationTransport()
        let runpod = GenerationTransport()
        session.gpu.provider = RunPodProvider(key: "first", transport: runpod)
        let replace = { session.gpu.provider = RunPodProvider(key: "second", transport: runpod) }
        if duringAccess { hub.onModelCheck = replace }
        do {
            let access = try await session.preflightHubRender(
                for: .fl2va, hasPendingRefPacks: false, privateInputs: true, repositories: "",
                token: "first-read", hubTransport: hub
            )
            if duringAccess { Issue.record("Account replacement escaped preflight.") } else { replace() }
            let graph = try H3CockpitGraph.bundled().prompt(
                for: .init(scene: "An empty pier.", seconds: 5, shotCount: 1, seed: 4),
                stage: .generateOnly, branches: [.manualPrompts],
                overrides: [.init(
                    node: "35",
                    input: "shots_json"
                ): .string(#"[{"text":"An empty pier.","seconds":5}]"#)]
            )
            let take = TakeRecord(
                takeID: UUID(), shotID: "pier", sceneRevision: 1,
                request: .init(recipeID: .clip, seed: 4, expectedFrameCount: 124, graph: graph), inputs: []
            )
            try await session.submitHubRender(
                take, project: project, sceneID: "scene", repositories: "", token: "first-read",
                hubTransport: hub, verifiedAccess: access
            )
            Issue.record("Unexpected serverless submission.")
        } catch {
            #expect(error.localizedDescription.contains("RunPod account changed"))
        }
        #expect(hub.calls.count == 2)
        #expect(runpod.calls.isEmpty)
        #expect(try secrets.read(session.gpu.renderTokenKey) == nil)
        #expect(session.compute.jobs.records.isEmpty)
    }
}
