// Anthropic Messages API over URLSession. Structured output via output_config.format (JSON
// Schema); tool mode via a strict tool with tool_choice auto; thinking follows the model list.

import Foundation

public struct AnthropicClient: ModelClient {
    public static let defaultBaseURL = URL(string: "https://api.anthropic.com")!
    public static let apiVersion = "2023-06-01"
    public static let defaultMaxTokens = 16000

    public let baseURL: URL
    public let apiKey: String
    public let requestedModel: String
    public let transport: any HTTPTransport
    public let bearerAuth: Bool
    let thinking: ThinkingShape
    private let clipStills: ClipStills?

    public init(
        apiKey: String,
        model: String,
        baseURL: URL = defaultBaseURL,
        transport: any HTTPTransport = URLSessionTransport(),
        bearerAuth: Bool = false,
        traits: ModelTraits? = nil,
        clipStills: ClipStills? = nil
    ) {
        self.apiKey = apiKey
        requestedModel = model
        self.baseURL = baseURL
        self.transport = transport
        self.bearerAuth = bearerAuth
        self.clipStills = clipStills
        thinking = (traits ?? ModelList.bundled.traits(for: model, on: .anthropic))
            .thinking ?? ThinkingShape(ask: .never)
    }

    public func request(
        instructions: String,
        messages: [ChatMessage],
        output: OutputRequest,
        settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)? = nil
    ) async throws -> ModelReply {
        var headers = ["anthropic-version": Self.apiVersion]
        headers[bearerAuth ? "Authorization" : "x-api-key"] = bearerAuth ? "Bearer \(apiKey)" : apiKey
        settings.mergeExtraHeaders(into: &headers)
        let body = try await requestBody(
            instructions: instructions, messages: MediaInput.showing(messages, clipsAs: clipStills),
            output: output, settings: settings
        )
        try MediaInput.checkVideoRequest(body, messages: messages)
        func ask() async throws -> JSONValue {
            try await ProviderHTTP.post(
                body, to: baseURL.appendingPathComponent("v1/messages"), headers: headers, transport: transport
            )
        }
        let first = try await ask()
        guard Self.missedSchema(first) else { return try Self.parse(first, mode: output.mode) }
        // The API says to discard such a reply and send the same request again. Both are billed, so both count.
        var reply = try await Self.parse(ask(), mode: output.mode)
        reply.usage = Self.usage(first).adding(reply.usage)
        reply.requestCount += 1
        return reply
    }

    // MARK: Request

    func requestBody(
        instructions: String,
        messages: [ChatMessage],
        output: OutputRequest,
        settings: RequestSettings
    ) throws -> JSONObject {
        var system = output.instructions(instructions)
        var outputConfig = JSONObject()
        var tools: JSONObject = [:]
        switch output.mode {
        case .native:
            outputConfig["format"] = .object(["type": .string("json_schema"), "schema": output.schema])
        case .prompted:
            break
        case .tool:
            // Forced tool_choice is HTTP 400 on current Claude models: a strict tool, auto choice
            // and a system instruction to call it.
            tools["tools"] = .array([
                .object([
                    "name": .string(output.name),
                    "description": .string(output.toolDescription),
                    "input_schema": output.schema,
                    "strict": .bool(true),
                ]),
            ])
            tools["tool_choice"] = .object(["type": .string("auto")])
            system += "\n\nCall the tool `\(output.name)` exactly once with your answer."
        }

        var body: JSONObject = try [
            "model": .string(requestedModel),
            "max_tokens": .int(settings.maxTokens ?? Self.defaultMaxTokens),
            "system": .string(system),
            "messages": .array(messages.map(Self.encode)),
        ]
        for (key, value) in tools.pairs {
            body[key] = value
        }
        if settings.thinks, thinking.ask != .never {
            if thinking.ask == .budget, let budget = thinking.budget(for: settings.thinkingEffort ?? .medium) {
                guard settings.maxTokens.map({ $0 > budget }) ?? true else {
                    throw ConfigurationError(
                        "model '\(requestedModel)' thinking budget \(budget) needs max_tokens greater than \(budget)"
                    )
                }
                body["thinking"] = .object(["type": .string("enabled"), "budget_tokens": .int(budget)])
                body["max_tokens"] = .int(settings.maxTokens ?? max(Self.defaultMaxTokens, budget + 4096))
            } else {
                body["thinking"] = .object(["type": .string("adaptive")])
            }
            if let level = settings.thinkingEffort.flatMap(thinking.level) {
                outputConfig["effort"] = .string(level)
            }
        } else if !thinking.fixedSampling {
            // The API rejects sampling parameters (temperature, top_p, top_k) once thinking is on.
            if let temperature = settings.temperature { body["temperature"] = .double(temperature) }
            if let topP = settings.topP { body["top_p"] = .double(topP) }
            if let topK = settings.topK { body["top_k"] = .int(topK) }
        }
        if let stop = settings.stopSequencesJSON { body["stop_sequences"] = stop }
        if let tier = Self.serviceTier(settings.serviceTier) { body["service_tier"] = .string(tier) }
        if !outputConfig.isEmpty {
            body["output_config"] = .object(outputConfig)
        }
        settings.mergeExtraBody(into: &body)
        return body
    }

    /// pydantic-ai's unified service_tier mapping: `auto` -> `auto`, `default` -> `standard_only`;
    /// `flex` and `priority` are not exposed by this field and are dropped.
    static func serviceTier(_ tier: String?) -> String? {
        switch tier {
        case "auto": "auto"
        case "default": "standard_only"
        default: nil
        }
    }

    private static func encode(_ message: ChatMessage) throws -> JSONValue {
        let blocks: [JSONValue] = switch message.role {
        case .assistant: [.object(["type": .string("text"), "text": .string(message.text)])]
        case .user: try message.content.map(block)
        }
        return .object(["role": .string(message.role.rawValue), "content": .array(blocks)])
    }

    private static func block(_ content: UserContent) throws -> JSONValue {
        switch content {
        case .video:
            throw MediaInput.unsupportedVideo()
        case .audio:
            throw MediaInput.unsupportedAudio()
        case let .text(text):
            .object(["type": .string("text"), "text": .string(text)])
        case let .image(data, mediaType):
            .object([
                "type": .string("image"),
                "source": .object([
                    "type": .string("base64"),
                    "media_type": .string(mediaType),
                    "data": .string(data.base64EncodedString()),
                ]),
            ])
        }
    }

    // MARK: Reply

    private static func missedSchema(_ envelope: JSONValue) -> Bool {
        envelope.field("stop_reason")?.stringValue == "schema_enforcement_failed"
    }

    static func parse(_ envelope: JSONValue, mode: OutputMode) throws -> ModelReply {
        if missedSchema(envelope) {
            throw ModelError.malformedReply("Claude twice sent a reply that did not fit the form Studio needs")
        }
        if envelope.field("stop_reason")?.stringValue == "refusal" {
            let explanation = envelope.field("stop_details")?.field("explanation")?.stringValue
            throw ModelError.malformedReply("refusal: \(explanation ?? "no explanation given")")
        }
        guard let blocks = envelope.field("content")?.arrayValue else {
            let detail = envelope.field("error")?.field("message")?.stringValue ?? "no content blocks in reply"
            throw ModelError.malformedReply(detail)
        }
        let text: String
        let toolUse = blocks.first { $0.field("type")?.stringValue == "tool_use" }
        if mode == .tool, let input = toolUse?.field("input") {
            text = input.pythonDumps()
        } else if let block = blocks.last(where: { $0.field("type")?.stringValue == "text" }),
                  let content = block.field("text")?.stringValue, !content.isEmpty {
            text = ReplyText.unfenced(content)
        } else {
            let stop = envelope.field("stop_reason")?.stringValue ?? "unknown"
            throw ModelError.malformedReply(
                "reply has no \(mode == .tool ? "tool_use or " : "")text block (stop_reason \(stop))"
            )
        }
        return ModelReply(text: text, servedModel: envelope.field("model")?.stringValue, usage: usage(envelope))
    }

    private static func usage(_ envelope: JSONValue) -> TokenUsage {
        let usage = envelope.field("usage")
        return TokenUsage(
            inputTokens: usage?.field("input_tokens")?.intValue,
            outputTokens: usage?.field("output_tokens")?.intValue
        )
    }
}
