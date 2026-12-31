@testable import ConceptCore
import Foundation
import Testing

private enum GatewayWire {
    static let caption = #"{"caption":"NORA7","usable":true,"note":null}"#
    static let keys = StaticKeyStore([
        .openrouter: "router-key", .vercel: "vercel-key", .gateway: "pylf_v1_us_test",
        .openai: "direct-openai", .anthropic: "direct-anthropic", .google: "direct-google",
        .xai: "direct-xai", .meta: "direct-meta",
    ])

    static func transport() throws -> StubTransport {
        let reply = try StubTransport.json([
            "model": "served", "modelVersion": "served",
            "choices": [["message": ["content": caption]]],
            "content": [["type": "text", "text": caption]],
            "candidates": [["content": ["parts": [["text": caption]]]]],
            "output": [["type": "message", "content": [["type": "output_text", "text": caption]]]],
        ])
        return StubTransport { _ in reply }
    }

    static func request(_ resolved: ResolvedEndpoint) async throws -> ModelReply {
        try await resolved.client.request(
            instructions: "Caption.",
            messages: [.user([.text("Image."), .image(data: Data([1, 2]), mediaType: "image/png")])],
            output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: resolved.outputMode),
            settings: resolved.settings
        )
    }
}

@Suite("gateway routing and authentication")
struct GatewayTests {
    @Test(arguments: [
        ("openrouter", "anthropic/claude-opus-5", "https://openrouter.ai/api/v1/chat/completions"),
        ("vercel", "anthropic/claude-opus-5", "https://ai-gateway.vercel.sh/v1/chat/completions"),
        ("gateway/openai", "gpt-6.2-sol", "https://gateway-us.pydantic.dev/proxy/openai/responses"),
        ("gateway/openai-responses", "gpt-6.2-sol", "https://gateway-us.pydantic.dev/proxy/openai/responses"),
        ("gateway/openai-chat", "gpt-6.2-sol", "https://gateway-us.pydantic.dev/proxy/openai/chat/completions"),
        ("gateway/responses", "gpt-6.2-sol", "https://gateway-us.pydantic.dev/proxy/openai/responses"),
        ("gateway/chat", "gpt-6.2-sol", "https://gateway-us.pydantic.dev/proxy/openai/chat/completions"),
        ("openai", "gpt-6.2-sol", "https://api.openai.com/v1/responses"),
        ("xai", "grok-4.7", "https://api.grok.com/v1/responses"),
        ("meta", "muse-spark-1.3", "https://api.meta.ai/v1/chat/completions"),
        ("gateway/anthropic", "claude-opus-5", "https://gateway-us.pydantic.dev/proxy/anthropic/v1/messages"),
        (
            "gateway/google",
            "gemini-helium",
            "https://gateway-us.pydantic.dev/proxy/google-vertex/v1beta1/publishers/google/models/gemini-helium:generateContent"
        ),
        (
            "gateway/google-cloud",
            "gemini-helium",
            "https://gateway-us.pydantic.dev/proxy/google-vertex/v1beta1/publishers/google/models/gemini-helium:generateContent"
        ),
    ])
    func nativeWire(kind: String, model: String, url: String) async throws {
        let transport = try GatewayWire.transport()
        let resolved = try Endpoints.resolve("\(kind):\(model)", keys: GatewayWire.keys, transport: transport)
        let reply = try await GatewayWire.request(resolved)
        #expect(reply.text == GatewayWire.caption)
        #expect(resolved.requested == model)
        let request = try #require(await transport.requests.first)
        #expect(request.url?.absoluteString == url)
        let key = switch kind {
        case _ where kind.hasPrefix("gateway/"): "pylf_v1_us_test"
        case "vercel": "vercel-key"
        case "openai", "xai", "meta": "direct-\(kind)"
        default: "router-key"
        }
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer \(key)")
        #expect(request.value(forHTTPHeaderField: "x-api-key") == nil)
        #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == (kind.contains("google") ? key : nil))
        let body = try JSONValue(parsing: #require(request.httpBody))
        #expect(body.field("model")?.stringValue == (kind.contains("google") ? nil : model))
        // Every Responses request opts out of retention; Chat Completions bodies carry no store.
        #expect(body.field("store") == (url.hasSuffix("/responses") ? .bool(false) : nil))
    }

    /// The gateway's Google routes are Vertex with bearer auth; direct `google` is the Developer
    /// API with only `x-goog-api-key`. The `api` flag changes model capabilities, not the URL, so
    /// the wire test above cannot see it.
    @Test(arguments: [
        ("gateway/google", GeminiClient.API.vertex, true),
        ("gateway/google-cloud", GeminiClient.API.vertex, true),
        ("google", GeminiClient.API.developer, false),
    ])
    func googleRoutesChooseTheGeminiAPI(kind: String, api: GeminiClient.API, bearer: Bool) throws {
        let resolved = try Endpoints.resolve(
            "\(kind):gemini-helium", keys: GatewayWire.keys, transport: GatewayWire.transport()
        )
        let client = try #require(resolved.client as? GeminiClient)
        #expect(client.api == api)
        #expect(client.bearerAuth == bearer)
    }

    /// Google's own names for its models start with `models/`. The way to ask for thinking must not change with it.
    @Test(arguments: ["google", "gateway/google", "gateway/google-cloud"])
    func googleResourceNamesKeepTheirThinkingFormat(kind: String) async throws {
        let transport = try GatewayWire.transport()
        let resolved = try Endpoints.resolve(
            EndpointSpec(kind: kind, model: "models/gemini-2.5-flash"),
            thinking: .medium, keys: GatewayWire.keys, transport: transport
        )
        _ = try await GatewayWire.request(resolved)
        let body = try JSONValue(parsing: #require(await transport.requests.first?.httpBody))
        let config = body.field("generationConfig")?.field("thinkingConfig")
        #expect(config?.field("thinkingBudget") == .int(8192))
        #expect(config?.field("thinkingLevel") == nil)
    }

    @Test(arguments: ["us", "eu"])
    func keyRegionChoosesFixedHost(_ region: String) async throws {
        let transport = try GatewayWire.transport()
        let resolved = try Endpoints.resolve(
            "gateway/openai:gpt-6.2-sol", keys: StaticKeyStore([.gateway: "pylf_v1_\(region)_test"]),
            transport: transport
        )
        _ = try await GatewayWire.request(resolved)
        #expect(await transport.requests.first?.url?.host() == "gateway-\(region).pydantic.dev")
    }

    @Test(arguments: ["openrouter", "vercel", "gateway/openai", "gateway/anthropic", "gateway/google"])
    func refusesJobHost(kind: String) throws {
        let error = #expect(throws: ConfigurationError.self) {
            try Endpoints.resolve(
                EndpointSpec(kind: kind, model: "model", baseURL: "https://job-controlled.test"), keys: GatewayWire.keys
            )
        }
        #expect(error?.message == "base_url is only meaningful for kind vllm, not '\(kind)'")
    }

    @Test(arguments: ["gateway", "gateway/", "gateway/evil", "gateway/bedrock", "gateway/groq"])
    func unsupportedProviderIsConfigurationError(_ kind: String) throws {
        #expect(throws: ConfigurationError.self) {
            try Endpoints.resolve(EndpointSpec(kind: kind, model: "model"), keys: GatewayWire.keys)
        }
    }

    @Test(arguments: ["not-regional", "pylf_v1_evil_test", "pylf_vX_us_test", "pylf_v1_us_", "pylf_v1_us_test\n"])
    func invalidGatewayKeyIsConfigurationError(_ key: String) throws {
        let error = #expect(throws: ConfigurationError.self) {
            try Endpoints.resolve("gateway/openai:gpt-6.2-sol", keys: StaticKeyStore([.gateway: key]))
        }
        #expect(error?.message == "Pydantic AI Gateway key must encode the supported us or eu region")
    }

    @Test func requiresOwnKey() throws {
        for (spec, provider): (String, Provider) in [
            ("vercel:openai/gpt-6.2-sol", .vercel),
            ("gateway/openai:gpt-6.2-sol", .gateway),
        ] {
            let error = #expect(throws: ModelError.self) {
                try Endpoints.resolve(spec, keys: StaticKeyStore([.openai: "direct", .anthropic: "direct"]))
            }
            guard case let .missingKey(actual) = error else { Issue.record("expected missing key"); continue }
            #expect(actual == provider)
        }
    }

    @Test(arguments: [(ThinkingLevel.minimal, "low"), (.medium, "medium"), (.xhigh, "high")])
    func openRouterReasoning(level: ThinkingLevel, effort: String) async throws {
        let transport = try GatewayWire.transport()
        let resolved = try Endpoints.resolve(
            "openrouter:openai/gpt-6.2-sol", thinking: level, keys: GatewayWire.keys, transport: transport
        )
        _ = try await GatewayWire.request(resolved)
        let body = try JSONValue(parsing: #require(await transport.requests.first?.httpBody))
        #expect(body.field("reasoning") == .object(["effort": .string(effort), "enabled": .bool(true)]))
        #expect(body.field("reasoning_effort") == nil)
    }
}

@Suite("Responses gateway wire")
struct ResponsesGatewayTests {
    @Test(arguments: [OutputMode.native, .tool, .prompted])
    func outputModes(_ mode: OutputMode) async throws {
        let response = try StubTransport.json([
            "model": "gpt-6.2-sol-served",
            "output": mode == .tool
                ? [["type": "function_call", "name": "Caption", "arguments": GatewayWire.caption]]
                : [["type": "message", "content": [["type": "output_text", "text": GatewayWire.caption]]]],
            "usage": ["input_tokens": 8, "output_tokens": 13],
        ])
        let transport = StubTransport { _ in response }
        let resolved = try Endpoints.resolve(
            EndpointSpec(kind: "gateway/openai", model: "gpt-6.2-sol", outputMode: mode, settings: [
                "max_tokens": .int(300), "top_p": .double(0.7), "extra_headers": .object(["X-Title": .string("test")]),
            ]),
            thinking: .low, keys: GatewayWire.keys, transport: transport
        )
        let reply = try await GatewayWire.request(resolved)
        #expect(reply.text == GatewayWire.caption)
        #expect(reply.servedModel == "gpt-6.2-sol-served")
        #expect(reply.usage == TokenUsage(inputTokens: 8, outputTokens: 13))
        let request = try #require(await transport.requests.first)
        #expect(request.value(forHTTPHeaderField: "X-Title") == "test")
        let body = try JSONValue(parsing: #require(request.httpBody))
        let input = try #require(body.field("input")?.arrayValue)
        // The system prompt is `instructions`, except prompted mode, where json_object needs it in input.
        let user = mode == .prompted ? input[1] : input[0]
        #expect(input.count == (mode == .prompted ? 2 : 1))
        #expect(input[0].field("role")?.stringValue == (mode == .prompted ? "system" : "user"))
        if mode == .prompted {
            #expect(body.field("instructions") == nil)
        } else {
            #expect(body.field("instructions")?.stringValue?.hasPrefix("Caption.") == true)
        }
        #expect(user.field("content")?.element(0)?.field("type")?.stringValue == "input_text")
        #expect(user.field("content")?.element(1)?.field("image_url")?.stringValue == "data:image/png;base64,AQI=")
        #expect(body.field("store") == .bool(false))
        #expect(body.field("max_output_tokens") == .int(300))
        #expect(body.field("reasoning") == .object(["effort": .string("low")]))
        if mode == .tool {
            #expect(body.field("tools")?.element(0)?.field("parameters") == Caption.jsonSchema)
            #expect(body.field("tool_choice") == .object(["type": .string("function"), "name": .string("Caption")]))
            #expect(body.field("text") == nil)
        } else {
            let type = mode == .native ? "json_schema" : "json_object"
            #expect(body.field("text")?.field("format")?.field("type")?.stringValue == type)
            if mode == .native { #expect(body.field("text")?.field("format")?.field("schema") == Caption.jsonSchema) }
            if mode == .prompted { #expect(input[0].field("content")?.stringValue?.contains("JSON object") == true) }
        }
    }

    @Test func extraBodyCannotTurnRetentionBackOn() throws {
        let body = try OpenAIResponsesClient.body(
            model: "gpt-6.2-sol", instructions: "Caption.", messages: [.user("Image.")],
            output: OutputRequest(name: Caption.schemaName, schema: Caption.jsonSchema, mode: .native),
            settings: RequestSettings(extraBody: ["store": .bool(true)]), thinking: ThinkingShape(ask: .never)
        )
        #expect(body["store"] == .bool(false))
    }

    @Test func refusalAndMalformedRepliesAreErrors() throws {
        for response: JSONValue in [
            .object(["output": .array([])]),
            .object(["output": .array([.object(["type": .string("message"), "content": .array([
                .object(["type": .string("refusal"), "refusal": .string("declined")]),
            ])])])]),
        ] {
            #expect(throws: ModelError.self) { try OpenAIResponsesClient.parse(response, mode: .native) }
        }
    }
}
