import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// RunPod and Hugging Face for one H3 queue. It stops the job at RunPod's door and keeps what was sent.
private actor PlainTakeWire: HTTPTransport {
    let gated: Bool
    let acceptedToken: String?
    private(set) var posts = [(path: String, body: JSONObject)]()
    private(set) var hubTokens = Set<String?>()
    private var environment: JSONObject

    init(gated: Bool = false, acceptedToken: String? = nil, environment: JSONObject = [:]) {
        self.gated = gated
        self.acceptedToken = acceptedToken
        self.environment = environment
    }

    var workerEnvironment: JSONObject {
        environment
    }

    var ranJobs: Int {
        posts.count { $0.path.hasSuffix("/run") }
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url!.path
        func reply(_ text: String, _ status: Int = 200) -> HTTPResponse {
            HTTPResponse(status: status, body: Data(text.utf8))
        }
        if request.url?.host == "huggingface.co" {
            let token = request.value(forHTTPHeaderField: "Authorization")
            hubTokens.insert(token)
            let known = token != nil && token == acceptedToken.map { "Bearer " + $0 }
            if path == "/api/whoami-v2" {
                return known ? reply(#"{"auth":{"accessToken":{"role":"read"}}}"#) : reply("{}", 401)
            }
            // Hugging Face refuses even an open file to a request with a rejected token.
            return reply("", known || (!gated && token == nil) ? 200 : 401)
        }
        let body = try request.httpBody.map { try JSONValue(parsing: $0).objectValue ?? [:] } ?? [:]
        if request.httpMethod != "GET" { posts.append((path, body)) }
        if let sent = body["env"]?.objectValue { environment = sent }
        if path.hasSuffix("/catalog/gpus") {
            return reply(#"{"gpus":[{"pool":"BLACKWELL_96","price":{"serverless":2.5}}]}"#)
        }
        if path.hasSuffix("/account/secrets"), request.httpMethod == "GET" { return reply(#"{"secrets":[]}"#) }
        if path.hasSuffix("/templates") { return reply(#"{"id":"template"}"#) }
        if path.hasSuffix("/graphql") { return reply(#"{"data":{"saveEndpoint":{"id":"queue"}}}"#) }
        if path.hasSuffix("/health") { return reply(#"{"jobs":{"inQueue":0,"inProgress":0}}"#) }
        if path.hasSuffix("/serverless/queue") {
            return HTTPResponse(status: 200, body: JSONValue.object([
                "image": .string(H3VideoVariant.renderImage), "env": .object(environment), "timeout": .int(900_000),
                "workers": .object(["min": .int(0), "max": .int(1), "idleTimeout": .int(5)]),
                "gpu": .object(["count": .int(1), "pools": .array([.string("BLACKWELL_96")])]),
            ]).pythonDumpsData())
        }
        if path.hasSuffix("/run") { return reply(#"{"message":"stopped by the test"}"#, 409) }
        return reply("{}")
    }
}

@MainActor @Suite("A take without a Hugging Face account")
struct PlainTakeTests {
    private let secret = PodSecrets.reference(H3VideoVariant.secret)

    private func submit(
        _ wire: PlainTakeWire, token: String = "", adapter: Bool = false, in session: StudioSession
    ) async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Pier")
        let shot = try #require(scene.shots.first)
        session.compute.jobs.makeBookmark = { Data($0.path.utf8) }
        session.compute.jobs.resolveBookmark = { URL(fileURLWithPath: String(bytes: $0, encoding: .utf8) ?? "") }
        let graph = try H3CockpitGraph.bundled().prompt(
            for: .init(scene: "An empty pier.", seconds: 5, shotCount: 1, seed: 4),
            stage: .generateOnly, branches: [.manualPrompts],
            overrides: [.init(node: "35", input: "shots_json"): .string(#"[{"text":"An empty pier.","seconds":5}]"#)]
        )
        let inputs = adapter ? [TakeInput(
            role: "adapter", slot: "actor", socket: CockpitLoRAValues.rows,
            digest: String(repeating: "1", count: 64), retainedPath: "unused"
        )] : []
        let take = TakeRecord(
            takeID: UUID(), shotID: shot.id, sceneRevision: 1,
            request: .init(recipeID: .clip, seed: 4, expectedFrameCount: 124, graph: graph), inputs: inputs
        )
        session.gpu.provider = RunPodProvider(key: "rpa_plain", transport: wire)
        try await session.submitHubRender(
            take, project: project, sceneID: scene.id, repositories: "", token: token, hubTransport: wire
        )
    }

    @Test func anOpenModelRendersWithoutATokenAnywhere() async throws {
        let wire = PlainTakeWire()
        let error = await #expect(throws: (any Error).self) { try await submit(wire, in: makeTestSession()) }
        #expect(error is RunPodServerless.SubmissionRejected, "\(String(describing: error))")
        #expect(await wire.ranJobs == 1)
        #expect(await wire.hubTokens == [nil])
        #expect(await wire.workerEnvironment["RENDER_REVISION"] != nil)
        #expect(await wire.workerEnvironment["HF_TOKEN"] == nil)
        #expect(await !wire.posts.contains { $0.path.hasSuffix("/account/secrets") })
    }

    /// An expired token must not stop a take that never needed one, and must not reach the worker.
    @Test func aRejectedTokenDoesNotStopAnOpenModel() async throws {
        let wire = PlainTakeWire()
        _ = await #expect(throws: (any Error).self) {
            try await submit(wire, token: "hf_expired", in: makeTestSession())
        }
        #expect(await wire.ranJobs == 1)
        #expect(await wire.workerEnvironment["HF_TOKEN"] == nil)
    }

    @Test func aGatedModelStopsWithTheReasonBeforeAnythingIsSent() async throws {
        let wire = PlainTakeWire(gated: true)
        let error = await #expect(throws: RenderModelGated.self) { try await submit(wire, in: makeTestSession()) }
        #expect(error?.localizedDescription.contains("huggingface.co/" + H3VideoVariant.repo) == true)
        #expect(await wire.posts.isEmpty)
        // With an accepted token the same take goes on, and the worker gets the token as a secret.
        let ready = PlainTakeWire(gated: true, acceptedToken: "hf_read")
        _ = await #expect(throws: (any Error).self) { try await submit(ready, token: "hf_read", in: makeTestSession()) }
        #expect(await ready.ranJobs == 1)
        #expect(await ready.workerEnvironment["HF_TOKEN"] == .string(secret))
    }

    @Test func aPrivateAdapterStillNeedsAToken() async throws {
        let wire = PlainTakeWire()
        let error = await #expect(throws: StudioError.self) {
            try await submit(wire, adapter: true, in: makeTestSession())
        }
        #expect(error?.localizedDescription == RenderHub.needsToken)
        #expect(await wire.posts.isEmpty)
    }

    @Test func decliningTheLicenceSendsNothingAndAcceptingAsksOnce() async throws {
        let session = makeTestSession()
        let wire = PlainTakeWire()
        var asked = [String](), answer = false
        session.compute.presentLicenceNotice = { asked.append($0.id); return answer }
        await #expect(throws: StudioError.self) { try await submit(wire, in: session) }
        #expect(await wire.posts.isEmpty)
        #expect(await wire.hubTokens.isEmpty)
        answer = true
        for _ in 1 ... 2 {
            _ = await #expect(throws: (any Error).self) { try await submit(wire, in: session) }
        }
        #expect(await wire.ranJobs == 2)
        #expect(asked.count == 2 && Set(asked).count == 1)
    }

    /// A queue made for plain takes learns about the token when a private file needs it, and forgets it again.
    @Test func oneQueueServesPlainAndPrivateTakes() async throws {
        let saved = RunPodServerless.Endpoint(
            endpointID: "queue", templateID: "template", image: H3VideoVariant.renderImage
        )
        let route = ServerlessRenderRoute.fl2va
        let wire = PlainTakeWire(environment: route.environment)
        for readsHub in [true, false] {
            let client = RunPodServerless(key: "key", transport: wire, render: route, readsHub: readsHub)
            _ = try await client.ensureEndpoint(saved, image: saved.image)
            #expect(await wire.workerEnvironment == route.environment(readsHub: readsHub))
            try await client.verifyRenderEndpoint(saved, route: route)
        }
    }

    @Test func setupAsksForHuggingFaceOnlyWhileTheModelIsGated() async throws {
        let session = makeTestSession()
        let route = ServerlessRenderRoute.fl2va
        let take = FilmSetup.Operation.take(publish: false, long: false)
        try await session.saveFilmKey("rpa_plain", account: "runpod", transport: PlainTakeWire())
        await session.filmAccounts.refresh(session, route: route, transport: PlainTakeWire(gated: true))
        #expect(session.filmSetup(for: route).outstanding(for: take) == [.readToken, .modelAccess])
        #expect(session.checkedRenderToken(for: route, privateInputs: false) == nil)
        await session.filmAccounts.refresh(session, route: route, transport: PlainTakeWire())
        #expect(session.filmSetup(for: route).outstanding(for: take).isEmpty)
        #expect(session.checkedRenderToken(for: route, privateInputs: false)?.isEmpty == true)
        #expect(session.checkedRenderToken(for: route, privateInputs: true) == nil)
    }

    @Test func aTokenSavedByAnEarlierVersionSurvivesANewRunPodKey() throws {
        let secrets = MemorySecretStore()
        let earlier = "\(H3VideoVariant.secret).\(SavedPod.fingerprint("rpa_first"))"
        try secrets.save("rpa_first", account: "runpod")
        try secrets.save("hf_reader", account: earlier)
        let session = makeTestSession(secrets: secrets)
        session.configureGPU()
        try secrets.save("rpa_second", account: "runpod")
        session.configureGPU()
        #expect(try secrets.read(session.gpu.renderTokenKey) == "hf_reader")
        #expect(try secrets.read(earlier)?.isEmpty != false)
    }
}
