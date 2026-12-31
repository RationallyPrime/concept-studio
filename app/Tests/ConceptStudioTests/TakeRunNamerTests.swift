import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

actor RunNameTestTransport: HTTPStreamingTransport {
    private(set) var requests: [URLRequest] = []
    private var replies: [HTTPResponse]
    private let stallPOST: Bool
    private let timeoutSignal = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
    private var pending: CheckedContinuation<Void, Never>?

    init(_ replies: [HTTPResponse] = [], stallPOST: Bool = false) {
        self.replies = replies
        self.stallPOST = stallPOST
    }

    static func reply(_ json: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(json.utf8))
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        let reply = replies.removeFirst()
        if stallPOST, request.httpMethod == "POST" {
            await withCheckedContinuation {
                pending = $0
                timeoutSignal.continuation.yield(())
            }
        }
        return reply
    }

    func releasePOST() {
        pending?.resume()
        pending = nil
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let reply = try await send(request)
        return HTTPStreamResponse(status: reply.status, body: AsyncThrowingStream {
            $0.yield(reply.body)
            $0.finish()
        })
    }

    func waitForTimeoutSignal() async throws {
        var iterator = timeoutSignal.stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    @MainActor func namer(session: StudioSession) -> TakeRunNamer? {
        session.takeRunNamer(transport: self) { _ in
            try await self.waitForTimeoutSignal()
        }
    }
}

@MainActor
struct TakeRunNamerTests {
    private func makeSession(
        preferences: UserDefaults,
        secrets: [String: String],
        signedInChatGPT: Bool = false,
        transport: any HTTPStreamingTransport
    ) throws -> StudioSession {
        let registration = ChatGPTRegistration(
            clientID: "oaiapp_naming", subject: "user", email: nil,
            tokens: ChatGPTTokens(
                accessToken: "plan-token", refreshToken: "refresh-token", idToken: "id-token",
                scopes: [ChatGPTAuth.directScope], expiresAt: .distantFuture, nonce: "nonce"
            )
        )
        let state = signedInChatGPT ? ChatGPTSavedState(hostID: "fixture", registrations: [registration]) : nil
        let credentials = try MemoryChatGPTCredentials(state)
        let chatGPT = ChatGPTAccounts(
            preferences: preferences,
            transport: transport,
            loadCredentials: { credentials.load() },
            saveCredentials: { credentials.save($0) }
        )
        return makeTestSession(
            preferences: preferences,
            secrets: MemorySecretStore(secrets),
            chatGPT: chatGPT
        )
    }

    @Test func usesOnlySelectedPromptProviderWithSingleAttemptAndNeverShopsOtherKeys() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let reply = #"{"content":[{"type":"text","text":"{\"name\":\"Hallway Crossing\"}"}],"stop_reason":"end_turn"}"#
        let transport = RunNameTestTransport([RunNameTestTransport.reply(reply)])
        let session = try makeSession(
            preferences: defaults.defaults,
            secrets: [
                "openrouter": "router-key",
                "gateway": "pylf_v1_us_gateway",
                "vercel": "vercel-key",
                "anthropic": "anthropic-key",
                "google": "gemini-key",
                "openai": "openai-key",
            ],
            signedInChatGPT: true,
            transport: transport
        )
        session.endpointKind = "openai"
        session.modelName = "caption-model"
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"

        let namer = try #require(transport.namer(session: session))
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == "Hallway Crossing")

        let requests = await transport.requests
        #expect(requests.count == 1)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[0].url?.host() == "api.anthropic.com")
        let body = try JSONValue(parsing: #require(requests[0].httpBody))
        #expect(body.objectValue?["model"] == .string("chosen-claude-prompt"))
    }

    @Test(arguments: [429, 500, 503, 401])
    func failedPromptProviderMakesZeroRetriesAndZeroProviderShopping(status: Int) async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(#"{"error":{"message":"Provider error"}}"#, status: status),
        ])
        let session = try makeSession(
            preferences: defaults.defaults,
            secrets: [
                "openrouter": "router-key",
                "anthropic": "anthropic-key",
                "openai": "openai-key",
                "google": "gemini-key",
            ],
            signedInChatGPT: true,
            transport: transport
        )
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"

        let namer = try #require(transport.namer(session: session))
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == nil)
        let requests = await transport.requests
        #expect(requests.count == 1)
        #expect(requests[0].httpMethod == "POST")
        #expect(requests[0].url?.host() == "api.anthropic.com")
    }

    @Test func missingKeyForSelectedProviderReturnsNilWithoutTryingOtherSavedKeys() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = RunNameTestTransport([])
        let session = try makeSession(
            preferences: defaults.defaults,
            secrets: ["openrouter": "router-key", "openai": "openai-key", "google": "gemini-key"],
            signedInChatGPT: true,
            transport: transport
        )
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"

        let namer = try #require(transport.namer(session: session))
        #expect(await namer.name(for: "Shot: Private shot.") == nil)
        #expect(await transport.requests.isEmpty)
    }

    @Test(arguments: [
        #"{"name":""}"#,
        #"{"name":"One Two Three Four Five Six"}"#,
        "not valid json",
    ])
    func invalidOrOversizedReplyReturnsNilWithoutRetrying(rawText: String) async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let payload = JSONValue.object([
            "content": .array([.object(["type": .string("text"), "text": .string(rawText)])]),
            "stop_reason": .string("end_turn"),
        ]).pythonDumps()
        let transport = RunNameTestTransport([RunNameTestTransport.reply(payload)])
        let session = try makeSession(
            preferences: defaults.defaults,
            secrets: ["anthropic": "anthropic-key", "openai": "openai-key"],
            transport: transport
        )
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"

        let namer = try #require(transport.namer(session: session))
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == nil)
        #expect(await transport.requests.count == 1)
    }

    @Test func timeoutBoundsRunNamingToThreeSecondsAndReturnsNil() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let reply = #"{"content":[{"type":"text","text":"{\"name\":\"Late Name\"}"}],"stop_reason":"end_turn"}"#
        let transport = RunNameTestTransport([RunNameTestTransport.reply(reply)], stallPOST: true)
        defer { Task { await transport.releasePOST() } }
        let session = try makeSession(
            preferences: defaults.defaults,
            secrets: ["anthropic": "anthropic-key", "openai": "openai-key"],
            transport: transport
        )
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"

        let now = ContinuousClock.now
        let namer = TakeRunNamer(
            endpoint: { try await session.promptEndpoint(for: .writeShotPrompt, transport: transport) },
            waitForDeadline: { deadline in
                #expect(now.duration(to: deadline) >= .seconds(3))
                #expect(ContinuousClock.now.duration(to: deadline) <= .seconds(3))
                try await transport.waitForTimeoutSignal()
            }
        )
        #expect(await namer.name(for: "Shot: Slow hall.") == nil)
        #expect(await transport.requests.count == 1)
    }

    @Test func demoModeReturnsNilNamer() {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["anthropic": "anthropic-key"])
        )
        session.demoMode = true
        session.shotPromptProvider = "anthropic"
        session.shotPromptModel = "chosen-claude-prompt"
        #expect(session.takeRunNamer() == nil)
    }
}
