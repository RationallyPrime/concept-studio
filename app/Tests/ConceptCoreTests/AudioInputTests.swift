@testable import ConceptCore
import Foundation
import Testing

@Suite("Native audio input across provider clients")
struct AudioInputTests {
    private let wavBytes = Data("RIFFtestWAVE".utf8)

    @Test func mediaInputClassifiesAudioSuffixesAndFormats() throws {
        for (suffix, mime, format) in [
            (".wav", "audio/wav", "wav"),
            (".mp3", "audio/mpeg", "mp3"),
            (".flac", "audio/flac", "flac"),
            (".m4a", "audio/mp4", "m4a"),
            (".ogg", "audio/ogg", "ogg"),
        ] {
            #expect(Sources.isAudio(suffix))
            let part = try MediaInput.content(data: wavBytes, suffix: suffix)
            #expect(part == .audio(data: wavBytes, mediaType: mime))
            #expect(Sources.audioFormat(for: mime) == format)
        }
    }

    @Test func geminiAndOpenRouterEncodeNativeAudioWhileUnsupportedRoutesRefuseIt() async throws {
        let messages = [ChatMessage.user([.text("Describe voice"), .audio(data: wavBytes, mediaType: "audio/wav")])]
        let output = OutputRequest(name: "D", schema: .object(["type": .string("object")]), mode: .native)

        let geminiTransport = RecordingTransport(reply: geminiReply)
        let gemini = GeminiClient(apiKey: "k", model: "gemini-2.5-flash", transport: geminiTransport)
        _ = try await gemini.request(instructions: "i", messages: messages, output: output, settings: RequestSettings())
        let geminiBody = try #require(await geminiTransport.lastBodyJSON())
        let geminiPart = geminiBody.field("contents")?.element(0)?.field("parts")?.element(1)?.field("inlineData")
        #expect(geminiPart?.field("mimeType")?.stringValue == "audio/wav")
        #expect(geminiPart?.field("data")?.stringValue == wavBytes.base64EncodedString())

        let routerTransport = RecordingTransport(reply: openAIReply)
        let router = OpenAICompatibleClient(
            baseURL: OpenAICompatibleClient.openRouterBaseURL, apiKey: "k", model: "google/gemini-2.5-flash",
            transport: routerTransport, reasoningDialect: .openRouter, acceptsVideo: true, acceptsAudio: true
        )
        _ = try await router.request(instructions: "i", messages: messages, output: output, settings: RequestSettings())
        let routerBody = try #require(await routerTransport.lastBodyJSON())
        let audioPart = routerBody.field("messages")?.element(1)?.field("content")?.element(1)
        #expect(audioPart?.field("type")?.stringValue == "input_audio")
        #expect(audioPart?.field("input_audio")?.field("format")?.stringValue == "wav")
        #expect(audioPart?.field("input_audio")?.field("data")?.stringValue == wavBytes.base64EncodedString())

        let vercel = OpenAICompatibleClient(
            baseURL: OpenAICompatibleClient.vercelBaseURL, apiKey: "k", model: "m", transport: routerTransport
        )
        let openAI = OpenAIResponsesClient(
            baseURL: OpenAIResponsesClient.openAIBaseURL, apiKey: "k", model: "gpt-5", transport: routerTransport
        )
        let anthropic = AnthropicClient(apiKey: "k", model: "claude", transport: routerTransport)
        for client in [vercel, openAI, anthropic] as [any ModelClient] {
            do {
                _ = try await client.request(
                    instructions: "i", messages: messages, output: output, settings: RequestSettings()
                )
                Issue.record("Expected unsupportedAudio for \(type(of: client))")
            } catch {
                #expect(MediaInput.isUnsupportedMediaError(error))
            }
        }
    }

    private var geminiReply: Data {
        let json: JSONValue = .object([
            "candidates": .array([.object([
                "content": .object(["parts": .array([.object(["text": .string("{}")])])]),
            ])]),
        ])
        return json.pythonDumpsData()
    }

    private var openAIReply: Data {
        let json: JSONValue = .object([
            "choices": .array([.object([
                "message": .object(["content": .string("{}")]),
            ])]),
        ])
        return json.pythonDumpsData()
    }
}

private actor RecordingTransport: HTTPTransport {
    let reply: Data
    var lastBody: Data?

    init(reply: Data) {
        self.reply = reply
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        lastBody = request.httpBody
        return HTTPResponse(status: 200, headers: [:], body: reply)
    }

    func lastBodyJSON() throws -> JSONValue? {
        try lastBody.map { try JSONDecoder().decode(JSONValue.self, from: $0) }
    }
}
