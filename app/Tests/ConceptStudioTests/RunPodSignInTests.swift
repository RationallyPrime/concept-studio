import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import Testing

/// RunPod's sign-up as its documentation describes it, with nothing sent anywhere.
private actor SignUpWire: HTTPTransport {
    struct Sent {
        let path: String
        let body: JSONObject
        let idempotency: String?
        let authorization: String?
    }

    static let key = "rpa_issued_fixture"
    private(set) var sent = [Sent]()
    private var answers: [String: [HTTPResponse?]]
    private let held: (entered: AsyncGate, release: AsyncGate)?

    /// A nil answer is a lost connection. The last answer for a path repeats.
    init(_ answers: [String: [HTTPResponse?]] = [:], held: (entered: AsyncGate, release: AsyncGate)? = nil) {
        self.answers = answers
        self.held = held
    }

    static func attempt(_ id: String = "attempt", expires: String = "2099-01-01T00:10:00Z") -> HTTPResponse {
        HTTPResponse(status: 201, body: Data("""
        {"attemptId":"\(id)","expiresAt":"\(expires)","resendAfter":"2020-01-01T00:01:00.000Z"}
        """.utf8))
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let path = request.url!.path
        let body = try request.httpBody.map { try JSONValue(parsing: $0).objectValue ?? [:] } ?? [:]
        sent.append(Sent(
            path: path, body: body, idempotency: request.value(forHTTPHeaderField: "Idempotency-Key"),
            authorization: request.value(forHTTPHeaderField: "Authorization")
        ))
        let step = path.hasSuffix("authentication-attempts") ? "start" : request.url!.lastPathComponent
        if step == "verify", let held {
            await held.entered.open()
            await held.release.wait()
        }
        if var queue = answers[step], let next = queue.first {
            if queue.count > 1 { queue.removeFirst() }
            answers[step] = queue
            guard let next else { throw URLError(.notConnectedToInternet) }
            return next
        }
        switch step {
        case "start": return Self.attempt()
        case "verify":
            return HTTPResponse(status: 200, body: Data("""
            {"userId":"user","credential":{"id":"cred","apiKey":"\(Self.key)"}}
            """.utf8))
        case "graphql":
            return HTTPResponse(status: 200, body: Data(#"{"data":{"myself":{"id":"user"}}}"#.utf8))
        default: return HTTPResponse(status: 200, body: Data("{}".utf8))
        }
    }

    func paths(_ step: String) -> [Sent] {
        sent.filter { $0.path.hasSuffix(step) }
    }
}

private final class RefusingSecrets: SecretStore, @unchecked Sendable {
    let kept = MemorySecretStore()
    var refuses = true

    func read(_ account: String) throws -> String? {
        try kept.read(account)
    }

    func save(_ value: String, account: String) throws {
        if refuses { throw StudioError.message("The Keychain is locked.") }
        try kept.save(value, account: account)
    }
}

@MainActor @Suite("RunPod email sign-in")
struct RunPodSignInTests {
    private func status(_ code: Int, headers: [String: String] = [:]) -> HTTPResponse {
        HTTPResponse(status: code, headers: headers, body: Data(#"{"detail":"artist@example.com rpa_secret"}"#.utf8))
    }

    private func atCode(_ wire: SignUpWire, _ session: StudioSession) async -> RunPodSignIn {
        let signIn = RunPodSignIn(transport: wire)
        await signIn.sendCode(to: " artist@example.com ", for: session)
        #expect(signIn.step == .code)
        return signIn
    }

    @Test func aCodeConnectsTheAccountAndTheKeyGoesOnlyToTheKeychain() async throws {
        let wire = SignUpWire()
        let session = makeTestSession()
        let signIn = await atCode(wire, session)
        await signIn.confirm("123 456", for: session)
        #expect(signIn.step == .connected)
        #expect(try session.secrets.read("runpod") == SignUpWire.key)
        #expect((session.gpu.provider as? RunPodProvider)?.key == SignUpWire.key)

        let start = try #require(await wire.paths("authentication-attempts").first)
        let verify = try #require(await wire.paths("verify").first)
        let verifier = try #require(verify.body["codeVerifier"]?.stringValue)
        #expect(verifier.wholeMatch(of: /[A-Za-z0-9._~-]{43,128}/) != nil)
        #expect(start.body["codeChallenge"]?.stringValue
            == ChatGPTAuth.encode(Data(SHA256.hash(data: Data(verifier.utf8)))))
        #expect(start.body["email"] == .string("artist@example.com"))
        #expect(verify.body["code"] == .string("123456"))
        // The secret that ties the code to this Mac is absent from the first request, and no key is sent yet.
        #expect(!JSONValue.object(start.body).pythonDumps().contains(verifier))
        #expect(start.authorization == nil && verify.authorization == nil)
        #expect(signIn.finding?.contains(SignUpWire.key) == false)
    }

    @Test func wrongCodesCountDownAndTheFifthEndsTheAttempt() async {
        let wire = SignUpWire(["verify": [status(422)]])
        let session = makeTestSession()
        let signIn = await atCode(wire, session)
        await signIn.confirm("12345", for: session)
        #expect(await wire.paths("verify").isEmpty)
        for _ in 1 ... 4 {
            await signIn.confirm("000000", for: session)
        }
        #expect(signIn.step == .code)
        #expect(signIn.problem?.contains("One try left.") == true)
        await signIn.confirm("000000", for: session)
        #expect(signIn.step == .email && signIn.email == "artist@example.com")
        #expect(signIn.problem?.contains("last try") == true)
        #expect((try? session.secrets.read("runpod")) == nil)
    }

    @Test(arguments: [(404, "no longer works"), (403, "paste it below")])
    func anEndedOrRefusedAttemptSaysWhatToDoWithoutRepeatingRunPodsText(status code: Int, expected: String) async {
        let session = makeTestSession()
        let signIn = await atCode(SignUpWire(["verify": [status(code)]]), session)
        await signIn.confirm("123456", for: session)
        #expect(signIn.step == .email)
        #expect(signIn.problem?.contains(expected) == true)
        #expect(signIn.problem?.contains("rpa_") == false && signIn.problem?.contains("artist@") == false)
    }

    @Test func losingTheConnectionRetriesTheSameRequestAndKeepsTheCode() async {
        let wire = SignUpWire([
            "start": [nil, SignUpWire.attempt()], "verify": [nil, status(429, headers: ["retry-after": "30"])],
        ])
        let session = makeTestSession()
        let signIn = RunPodSignIn(transport: wire)
        await signIn.sendCode(to: "artist@example.com", for: session)
        #expect(signIn.step == .email && signIn.problem?.contains("internet connection") == true)
        await signIn.sendCode(to: "artist@example.com", for: session)
        // The same request ID and challenge make RunPod return the first attempt instead of a second email.
        let starts = await wire.paths("authentication-attempts")
        #expect(starts.count == 2 && starts[0].idempotency == starts[1].idempotency)
        #expect(starts[0].body == starts[1].body)
        await signIn.confirm("123456", for: session)
        #expect(signIn.step == .code)
        await signIn.confirm("123456", for: session)
        #expect(signIn.step == .code && signIn.problem?.contains("30 seconds") == true)
    }

    /// The sheet can close while RunPod is making the key. The key exists once, so it must still be saved.
    @Test func closingTheSheetWhileTheKeyIsMadeStillSavesIt() async throws {
        let held = (entered: AsyncGate(), release: AsyncGate())
        let session = makeTestSession()
        let signIn = await atCode(SignUpWire(held: held), session)
        let view = ShotControls(content: RunPodConnectView(session: session))
        let confirming = Task { await signIn.confirm("123456", for: session) }
        await held.entered.wait()
        view.close()
        signIn.startOver()
        await held.release.open()
        await confirming.value
        #expect(try session.secrets.read("runpod") == SignUpWire.key)
        #expect(signIn.step == .connected)
    }

    @Test func aKeyTheKeychainRefusesIsKeptUntilItCanBeSaved() async throws {
        let secrets = RefusingSecrets()
        let session = makeTestSession(secrets: secrets)
        let wire = SignUpWire()
        let signIn = await atCode(wire, session)
        await signIn.confirm("123456", for: session)
        #expect(signIn.step == .unsaved)
        #expect(signIn.problem?.contains(SignUpWire.key) == false)
        signIn.startOver()
        #expect(signIn.step == .unsaved)
        secrets.refuses = false
        await signIn.saveAgain(for: session)
        #expect(signIn.step == .connected)
        #expect(try secrets.read("runpod") == SignUpWire.key)
        #expect(await wire.paths("verify").count == 1)
    }

    @Test func aKeyThatCannotOpenQueuesIsSavedButNamedClearly() async throws {
        let wire = SignUpWire(["serverless": [status(403)], "graphql": [status(401)], "pods": [status(500)]])
        let session = makeTestSession()
        let signIn = await atCode(wire, session)
        await signIn.confirm("123456", for: session)
        #expect(try session.secrets.read("runpod") == SignUpWire.key)
        let finding = try #require(signIn.finding)
        #expect(finding.contains("render queues or the service that creates queues"))
        #expect(finding.contains("full access"))
        #expect(!finding.contains("rented GPUs"))
    }

    @Test func anExpiredCodeSendsThePersonBackToTheEmailStep() async {
        let session = makeTestSession()
        let signIn = await atCode(SignUpWire(["start": [SignUpWire.attempt(expires: "2030-01-01T00:00:00Z")]]), session)
        signIn.dropExpiredCode(now: Date(timeIntervalSince1970: 1_800_000_000))
        #expect(signIn.step == .code)
        signIn.dropExpiredCode(now: Date(timeIntervalSince1970: 1_900_000_000))
        #expect(signIn.step == .email && signIn.problem?.contains("new one") == true)
    }

    /// A sign-in answer can carry a key or an address, and developer tracing records refused answers.
    @Test func signUpTrafficStaysOutOfDeveloperTracing() throws {
        let live = try #require(RunPodSignUp.liveTransport as? URLSessionTransport)
        #expect(!live.observed)
        #expect((live.refusingRedirects(timeout: nil) as? URLSessionTransport)?.observed == false)
    }
}
