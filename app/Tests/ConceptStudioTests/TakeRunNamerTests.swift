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

    @MainActor func namer(keys: any KeyStore, signedIn: Bool = false) throws -> TakeRunNamer {
        let registration = ChatGPTRegistration(
            clientID: "oaiapp_naming", subject: "user", email: nil,
            tokens: ChatGPTTokens(
                accessToken: "plan-token", refreshToken: "refresh-token", idToken: "id-token",
                scopes: [ChatGPTAuth.directScope], expiresAt: .distantFuture, nonce: "nonce"
            )
        )
        let state = signedIn ? ChatGPTSavedState(hostID: "fixture", registrations: [registration]) : nil
        let credentials = try MemoryChatGPTCredentials(state)
        let chatGPT = try ChatGPTAccounts(
            preferences: #require(UserDefaults(suiteName: "run-name-tests." + UUID().uuidString)),
            transport: self, loadCredentials: { credentials.load() }, saveCredentials: { credentials.save($0) }
        )
        return TakeRunNamer(keys: keys, chatGPT: chatGPT, transport: self) { _ in
            var iterator = self.timeoutSignal.stream.makeAsyncIterator()
            _ = await iterator.next()
            try Task.checkCancellation()
        }
    }
}

@MainActor
struct TakeRunNamerTests {
    private let keys = StaticKeyStore([
        .openrouter: "router-key", .gateway: "pylf_v1_us_gateway", .vercel: "vercel-key",
        .anthropic: "anthropic-key", .google: "gemini-key", .openai: "openai-key",
    ])

    private let routes = [
        ("openrouter.ai", "anthropic/claude-haiku-5.5"),
        ("gateway-us.pydantic.dev", "claude-haiku-5-5"),
        ("ai-gateway.vercel.sh", "anthropic/claude-haiku-5.5"),
        ("api.anthropic.com", "claude-haiku-5-5"),
        ("generativelanguage.googleapis.com", "gemini-4-hydrogen"),
        ("api.openai.com", "gpt-6-luna"),
    ]

    @Test(arguments: 0 ..< 6)
    func firstWorkingProviderInOrder(index: Int) async throws {
        let (host, model) = routes[index]
        var replies = Array(repeating: HTTPResponse(status: 401), count: index)
        if index == 0 { replies.append(.init(status: 200)) } // OpenRouter key check
        let text = #"{\"name\":\"Hallway Crossing\"}"#
        let catalog: String
        let result: String
        switch index {
        case 1, 3:
            catalog = #"{"data":[{"id":"\#(model)"}]}"#
            result = #"{"content":[{"type":"text","text":"\#(text)"}],"stop_reason":"end_turn"}"#
        case 4:
            catalog = #"{"models":[{"name":"models/\#(model)","supportedGenerationMethods":["generateContent"]}]}"#
            result = #"{"candidates":[{"content":{"parts":[{"text":"\#(text)"}]}}]}"#
        case 5:
            catalog = #"{"data":[{"id":"gpt-6.2-astra"},{"id":"gpt-6.1-terra"},{"id":"\#(model)"}]}"#
            result = Self.responsesBody(text)
        default:
            catalog = #"{"data":[{"id":"\#(model)"}]}"#
            result = #"{"choices":[{"message":{"content":"\#(text)"}}]}"#
        }
        replies += [RunNameTestTransport.reply(catalog), RunNameTestTransport.reply(result)]
        let transport = RunNameTestTransport(replies)
        let namer = try transport.namer(keys: keys)
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == "Hallway Crossing")
        let requests = await transport.requests
        let probes = routes.prefix(index + 1).map(\.0) + (index == 0 ? [host] : [])
        #expect(requests.filter { $0.httpMethod == "GET" }.compactMap { $0.url?.host() } == probes)
        let posts = requests.filter { $0.httpMethod == "POST" }
        let post = try #require(posts.first)
        #expect(posts.count == 1 && post.url?.host() == host)
        let body = try JSONValue(parsing: #require(post.httpBody))
        if index == 4 {
            #expect(post.url?.path.contains(model + ":generateContent") == true)
        } else {
            #expect(body.objectValue?["model"] == .string(model))
        }
    }

    @Test func chatGPTUsesItsOwnModelListAndWinsOverConfiguredKeys() async throws {
        let models = """
        {"models":[
          {"slug":"gpt-6.2-sol","display_name":"GPT-6.2 Sol","visibility":"list"},
          {"slug":"gpt-6-luna","display_name":"GPT-6 Luna","visibility":"list"},
          {"slug":"gpt-5-nano","display_name":"GPT-5 Nano","visibility":"hidden"}
        ]}
        """
        let response = Self.responsesBody(#"{\"name\":\"Hallway Crossing\"}"#)
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(models),
            RunNameTestTransport.reply("data: {\"type\":\"response.completed\",\"response\":\(response)}\n\n"),
        ])
        let namer = try transport.namer(keys: keys, signedIn: true)
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == "Hallway Crossing")
        let requests = await transport.requests
        #expect(requests.compactMap { $0.url?.path } == ["/v1/models", "/v1/responses"])
        #expect(requests.allSatisfy { $0.value(forHTTPHeaderField: "Authorization") == "Bearer plan-token" })
        let post = try #require(requests.last?.httpBody)
        #expect(try JSONValue(parsing: post).objectValue?["model"] == .string("gpt-6-luna"))
    }

    @Test(arguments: [#"{"models":[]}"#, nil])
    func chatGPTThatCannotNameFallsThroughToConfiguredKeys(planModels: String?) async throws {
        let text = #"{\"name\":\"Hallway Crossing\"}"#
        let transport = RunNameTestTransport([
            planModels.map { RunNameTestTransport.reply($0) } ?? HTTPResponse(status: 500),
            RunNameTestTransport.reply(#"{"data":[{"id":"claude-haiku-5-5"}]}"#),
            RunNameTestTransport.reply(#"{"content":[{"type":"text","text":"\#(text)"}],"stop_reason":"end_turn"}"#),
        ])
        let namer = try transport.namer(keys: StaticKeyStore([.anthropic: "anthropic-key"]), signedIn: true)
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == "Hallway Crossing")
        let posts = await transport.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.compactMap { $0.url?.host() } == ["api.anthropic.com"])
    }

    @Test func failedCallHandsOverToTheNextAccess() async throws {
        let text = #"{\"name\":\"Hallway Crossing\"}"#
        let transport = RunNameTestTransport([
            HTTPResponse(status: 200), // OpenRouter key check
            RunNameTestTransport.reply(#"{"data":[{"id":"anthropic/claude-haiku-5.5"}]}"#),
            RunNameTestTransport.reply(#"{"error":{"message":"Rate limited"}}"#, status: 429),
            RunNameTestTransport.reply(#"{"data":[{"id":"claude-haiku-5-5"}]}"#),
            RunNameTestTransport.reply(#"{"content":[{"type":"text","text":"\#(text)"}],"stop_reason":"end_turn"}"#),
        ])
        let namer = try transport.namer(keys: StaticKeyStore([.openrouter: "router-key", .anthropic: "anthropic-key"]))
        #expect(await namer.name(for: "Shot: The figure crosses the hall.") == "Hallway Crossing")
        let posts = await transport.requests.filter { $0.httpMethod == "POST" }
        #expect(posts.compactMap { $0.url?.host() } == ["openrouter.ai", "api.anthropic.com"])
    }

    @Test func catalogMustListRequestedModelBeforeSendingShotText() async throws {
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(#"{"data":[{"id":"claude-haiku-4-5"}]}"#),
        ])
        let namer = try transport.namer(keys: StaticKeyStore([.anthropic: "configured"]))
        #expect(await namer.name(for: "Shot: Private shot.") == nil)
        #expect(await transport.requests.map(\.httpMethod) == ["GET"])
    }

    private static func responsesBody(_ text: String) -> String {
        #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","#
            + #""content":[{"type":"output_text","text":"\#(text)"}]}]}"#
    }
}
