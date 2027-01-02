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
    /// Where Hugging Face sends the person who may read the private adapter.
    let link: String?
    private(set) var posts = [(path: String, body: JSONObject)]()
    private(set) var hubTokens = Set<String?>()
    private var environment: JSONObject

    init(gated: Bool = false, acceptedToken: String? = nil, environment: JSONObject = [:], link: String? = nil) {
        self.gated = gated
        self.link = link
        self.acceptedToken = acceptedToken
        self.environment = environment
    }

    var workerEnvironment: JSONObject {
        environment
    }

    var ranJobs: Int {
        posts.count { $0.path.hasSuffix("/run") }
    }

    /// Hugging Face redirects a file request to its storage, so only a caller that refuses redirects sees a link.
    private struct Direct: HTTPTransport {
        let wire: PlainTakeWire

        func send(_ request: URLRequest) async throws -> HTTPResponse {
            try await wire.answer(request)
        }
    }

    nonisolated func refusingRedirects(timeout _: TimeInterval?) -> any HTTPTransport {
        Direct(wire: self)
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let reply = try await answer(request)
        return reply.status == 302 ? HTTPResponse(status: 200) : reply
    }

    private func answer(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url!.path
        func reply(_ text: String, _ status: Int = 200) -> HTTPResponse {
            HTTPResponse(status: status, body: Data(text.utf8))
        }
        if request.url?.host == "huggingface.co" {
            let token = request.value(forHTTPHeaderField: "Authorization")
            if path.contains("/person/") {
                // The worker must be refused, or the take would need no link.
                guard token == "Bearer old-access" else { return reply("", 401) }
                guard request.httpMethod == "HEAD" else { return reply(Self.adapterRepo) }
                return HTTPResponse(status: 302, headers: link.map { ["location": $0] } ?? [:])
            }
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
        if path.contains("/account/secrets") { return reply("{}") }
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
        if path.hasSuffix("/run") { return reply(#"{"message":"stopped by the test"}"#, 400) }
        return reply("{}")
    }
}

extension PlainTakeWire {
    static let digest = String(repeating: "1", count: 64)
    static let pin = "https://huggingface.co/person/adapters/resolve/"
        + String(repeating: "c", count: 40) + "/actor.safetensors"
    static let adapterRepo = """
    {"sha":"\(String(repeating: "c", count: 40))","siblings":[
    {"rfilename":"actor.safetensors","size":64,"lfs":{"sha256":"\(digest)"}}]}
    """
    static func signed(minutes: Double, host: String = "us.cdn.hf.co") -> String {
        "https://\(host)/file?Expires=\(Int(Date().addingTimeInterval(minutes * 60).timeIntervalSince1970))&Signature=s"
    }
}

@MainActor @Suite("A take without a Hugging Face account")
struct PlainTakeTests {
    private let secret = PodSecrets.reference(H3VideoVariant.secret)

    private func submit(
        _ wire: PlainTakeWire, token: String = "", adapter: Bool = false, in session: StudioSession,
        sent: (TakeRecord) throws -> Void = { _ in }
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
            digest: PlainTakeWire.digest, retainedPath: "unused", publishedRepo: "person/adapters"
        )] : []
        let take = TakeRecord(
            takeID: UUID(), shotID: shot.id, sceneRevision: 1,
            request: .init(recipeID: .clip, seed: 4, expectedFrameCount: 124, graph: graph), inputs: inputs
        )
        session.gpu.provider = RunPodProvider(key: "rpa_plain", transport: wire)
        defer {
            if let saved = try? project.take(sceneID: scene.id, shotID: shot.id, id: take.takeID) { try? sent(saved) }
        }
        try await session.submitHubRender(
            take, project: project, sceneID: scene.id, repositories: "", token: token, hubTransport: wire
        )
    }

    private func signedIn(approved: Bool = false, hours: Double = 8) async throws -> StudioSession {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord()])
        if approved {
            try store.save(huggingFaceSavedRecord(), account: HuggingFaceGrant.modelReader.account)
        }
        let fixture = HuggingFaceAuthFixture(), reading = HuggingFaceAuthFixture()
        await reading.configure(
            scope: HuggingFaceGrant.modelReader.scopes.joined(separator: " "), expiresIn: hours * 3600
        )
        let session = StudioSession(
            preferences: isolatedPreferences(), huggingFace: huggingFaceTestConnection(store, fixture),
            modelReader: huggingFaceTestConnection(store, reading, grant: .modelReader),
            secrets: store, computeURL: temporaryTestDirectory().appendingPathComponent("compute.json")
        )
        session.compute.presentLicenceNotice = { _ in true }
        return session
    }

    /// The sign-in can write, so RunPod gets a link to the one file and the take keeps the pinned address.
    @Test func aPrivateFileTravelsAsALinkAndTheSignInStaysHere() async throws {
        let link = PlainTakeWire.signed(minutes: 60)
        let wire = PlainTakeWire(link: link)
        var saved: TakeRecord?
        let error = await #expect(throws: (any Error).self) {
            try await submit(wire, adapter: true, in: signedIn()) { saved = $0 }
        }
        #expect(error is RunPodServerless.SubmissionRejected, "\(String(describing: error))")
        let posts = await wire.posts
        let run = try #require(posts.first { $0.path.hasSuffix("/run") })
        #expect(JSONValue.object(run.body).pythonDumps().contains(link))
        for post in posts {
            let body = JSONValue.object(post.body).pythonDumps()
            #expect(!body.contains("old-access") && !body.contains(PlainTakeWire.pin))
        }
        #expect(await wire.workerEnvironment["RENDER_ASSET_HOST"] == .string("us.cdn.hf.co"))
        #expect(await wire.workerEnvironment["HF_TOKEN"] == nil)
        let take = try #require(saved)
        #expect(take.execution.hubFiles?[PlainTakeWire.digest]?.url == PlainTakeWire.pin)
        #expect(try JSONEncoder().encode(take).range(of: Data("Signature".utf8)) == nil)
    }

    @Test(arguments: [
        PlainTakeWire.signed(minutes: 5), PlainTakeWire.signed(minutes: 60, host: "elsewhere.example"),
        "https://us.cdn.hf.co/file?Signature=s", nil,
    ])
    func aLinkThatMightNotWorkStopsTheTakeBeforeItCosts(link: String?) async throws {
        let wire = PlainTakeWire(link: link)
        var saved: TakeRecord?
        await #expect(throws: RenderLinks.Problem.unavailable) {
            try await submit(wire, adapter: true, in: signedIn()) { saved = $0 }
        }
        #expect(await wire.ranJobs == 0)
        #expect(saved?.execution.failure?.contains("Nothing was sent") == true)
    }

    @Test func anApprovalThatEndsBeforeARenderCouldIsNotSent() async throws {
        let wire = PlainTakeWire(gated: true, acceptedToken: "fresh-access")
        let session = try await signedIn(approved: true, hours: 1)
        await #expect(throws: StudioError.self) { try await submit(wire, in: session) }
        #expect(await wire.posts.isEmpty)
    }

    /// Nobody takes a picture job out of the queue, and RunPod may start it 26 minutes after it was sent.
    @Test func aLinkMustOutlastTheWaitOfAJobNobodyWatches() async throws {
        let wire = PlainTakeWire(link: PlainTakeWire.signed(minutes: 24))
        let hub = try await signedIn().renderHub(token: "", transport: wire)
        let payload: JSONObject = ["assets": .array([.object(["url": .string(PlainTakeWire.pin)])])]
        let route = ServerlessRenderRoute.h3Image
        let queue = try RunPodServerless.Endpoint(
            endpointID: "queue", templateID: "template", image: route.image()
        )
        let client = RunPodServerless(key: "rpa_test", transport: wire, render: route)
        await #expect(throws: RenderLinks.Problem.unavailable) {
            _ = try await client.linked(payload, hub: hub, on: queue, watched: false)
        }
        #expect(try await hub.links(in: payload) != nil)
    }

    /// A saved Cockpit run too big to send inline is a private file of its own, beside the other inputs.
    @Test func aContinuedCockpitRunTravelsAsALink() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        func request(_ action: String) throws -> CockpitServerlessRequest {
            let graph = try H3CockpitGraph.bundled().prompt(
                for: .init(scene: "", seconds: 2, shotCount: 1, seed: 4),
                stage: .generateOnly, branches: [.manualPrompts],
                overrides: [
                    .init(node: "71", input: "action"): .string(action),
                    .init(node: "35", input: "shots_json"): .string(#"[{"text":"An empty pier.","seconds":2}]"#),
                ]
            )
            return try CockpitServerlessRequest(graph: graph, stage: .generateOnly, project: root)
        }
        let run = try CockpitServerlessRequest.stateURL(in: root, key: request("generate").stateKey)
        try AtomicFile.write(Data(count: RunPodServerless.maxRequestBytes), to: run)
        let next = try request("reroll last")
        let file = try #require(next.files.first { $0.name == "run" && $0.upload }).source
        let payload = try next.payload(pins: [
            file.sha256: RenderHubFile(url: PlainTakeWire.pin, sha256: file.sha256, bytes: file.bytes),
        ])
        let link = PlainTakeWire.signed(minutes: 60)
        let hub = try await signedIn().renderHub(token: "", transport: PlainTakeWire(link: link))
        let sent = try #require(try await hub.links(in: payload)).payload
        #expect(sent["run"]?.objectValue?["url"] == .string(link))
        #expect(sent["run"]?.objectValue?["sha256"] == .string(file.sha256))
    }

    /// The approval opens the model. It cannot open the person's own adapter, and this worker takes no links for one.
    @Test func aGatedModelGetsTheReadingApprovalOnly() async throws {
        let wire = PlainTakeWire(gated: true, acceptedToken: "fresh-access", link: PlainTakeWire.signed(minutes: 60))
        let session = try await signedIn(approved: true)
        _ = await #expect(throws: RunPodServerless.SubmissionRejected.self) { try await submit(wire, in: session) }
        #expect(await wire.workerEnvironment["HF_TOKEN"] == .string(secret))
        let secrets = await wire.posts.filter { $0.path.contains("/account/secrets") }
        #expect(secrets.count == 1 && secrets.first?.body["value"] == .string("fresh-access"))
        let hub = try await session.renderHub(token: "", transport: wire).access(to: .ltx25, privateInputs: true)
        #expect(hub.token == "fresh-access")
        await #expect(throws: RenderLinks.Problem.needsToken) {
            _ = try await hub.links(in: ["adapter": .object(["url": .string(PlainTakeWire.pin)])])
        }
        // An add-on with terms of its own names the page where they are accepted.
        let error = await #expect(throws: RenderModelGated.self) {
            _ = try await hub.links(in: ["ic_adapter": .object(["url": .string(PlainTakeWire.pin)])])
        }
        #expect(PlainTakeWire.pin.hasPrefix("https://huggingface.co/" + (error?.repo ?? "none") + "/resolve/"))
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
        #expect(error?.localizedDescription == RenderHub.needsAccount)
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
        // The address of private files stays, because an earlier take may still need it.
        let host = (RunPodServerless.linkHost, JSONValue.string("us.cdn.hf.co"))
        let wire = PlainTakeWire(environment: JSONObject(route.environment.pairs + [host]))
        for readsHub in [true, false] {
            let client = RunPodServerless(key: "key", transport: wire, render: route, readsHub: readsHub)
            _ = try await client.ensureEndpoint(saved, image: saved.image)
            #expect(await wire.workerEnvironment["HF_TOKEN"] == (readsHub ? .string(secret) : nil))
            #expect(await wire.workerEnvironment[host.0] == host.1)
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
