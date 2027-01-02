import ConceptCore
import Foundation
import Synchronization
import Testing

private struct StubHTTPTransport: HTTPTransport {
    let handler: @Sendable (URLRequest) throws -> HTTPResponse

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try handler(request)
    }
}

private final class StubRealtimeConnection: VoiceRealtimeConnection, Sendable {
    let sent = Mutex<[String]>([])
    let closed = Mutex<Bool>(false)
    private let incoming: Mutex<[String]>

    init(messages: [String]) {
        incoming = Mutex(messages)
    }

    func send(_ text: String) async throws {
        sent.withLock { $0.append(text) }
    }

    func receive() async throws -> String {
        let next = incoming.withLock { list -> String? in
            guard !list.isEmpty else { return nil }
            return list.removeFirst()
        }
        guard let next else { throw URLError(.networkConnectionLost) }
        return next
    }

    func close() async {
        closed.withLock { $0 = true }
    }
}

private struct StubRealtimeTransport: VoiceRealtimeTransport {
    let onConnect: @Sendable (URLRequest) throws -> StubRealtimeConnection

    func connect(_ request: URLRequest) async throws -> any VoiceRealtimeConnection {
        try onConnect(request)
    }
}

@Suite("Voice casting client")
struct VoiceCastingClientTests {
    private static func sinePCM16(amplitude: Double = 0.25, seconds: Double = 0.5, sampleRate: Int = 24000) -> Data {
        let count = Int(Double(sampleRate) * seconds)
        var data = Data(capacity: count * 2)
        for index in 0 ..< count {
            let value = sin(2 * Double.pi * 440 * Double(index) / Double(sampleRate)) * amplitude
            var sample = Int16(max(-32767, min(32767, (value * 32767).rounded()))).littleEndian
            withUnsafeBytes(of: &sample) { data.append(contentsOf: $0) }
        }
        return data
    }

    @Test func onlyLabsWithASavedKeyCanSpeak() throws {
        let keys = StaticKeyStore([.openai: "  ", .google: "gemini-key"])
        let client = VoiceCastingClient(keys: keys)
        #expect(try client.availableProviders() == [.gemini])
    }

    @Test func openAIUsesFullSizeRealtimeModelAndPreservesProvenance() async throws {
        let pcm = Self.sinePCM16()
        let firstHalf = Data(pcm.prefix(pcm.count / 2))
        let secondHalf = Data(pcm.dropFirst(pcm.count / 2))
        let connection = StubRealtimeConnection(messages: [
            #"{"type":"session.created","session":{"model":"gpt-realtime-2.1"}}"#,
            #"{"type":"response.output_audio.delta","delta":"\#(firstHalf.base64EncodedString())"}"#,
            #"{"type":"response.output_audio_transcript.delta","delta":"Stay close. "}"#,
            #"{"type":"response.output_audio.delta","delta":"\#(secondHalf.base64EncodedString())"}"#,
            #"{"type":"response.output_audio_transcript.delta","delta":"Do not look back."}"#,
            #"{"type":"response.done","response":{"id":"resp_123","status":"completed","usage":{"total_tokens":42}}}"#,
        ])
        let seenRequest = Mutex<URLRequest?>(nil)
        let realtime = StubRealtimeTransport { request in
            seenRequest.withLock { $0 = request }
            return connection
        }
        let fixedDate = Date(timeIntervalSince1970: 1_797_860_000)
        let client = VoiceCastingClient(
            keys: StaticKeyStore([.openai: "oa-secret-key"]),
            realtimeTransport: realtime,
            now: { fixedDate }
        )
        let request = VoiceAuditionRequest(
            provider: .openAI,
            voiceID: "cedar",
            lines: ["Stay close.", "Do not look back."],
            direction: "Quiet urgency, steady breath.",
            language: "is"
        )
        let result = try await client.audition(request)

        let urlReq = try #require(seenRequest.withLock { $0 })
        #expect(urlReq.url?.absoluteString == "wss://api.openai.com/v1/realtime?model=gpt-realtime-2.1")
        #expect(urlReq.value(forHTTPHeaderField: "Authorization") == "Bearer oa-secret-key")
        let sentPayload = try #require(connection.sent.withLock { $0.first })
        let sentJSON = try #require(JSONSerialization.jsonObject(with: Data(sentPayload.utf8)) as? [String: Any])
        #expect(sentJSON["type"] as? String == "response.create")
        let responseObj = try #require(sentJSON["response"] as? [String: Any])
        #expect(responseObj["output_modalities"] as? [String] == ["audio"])
        let instructions = try #require(responseObj["instructions"] as? String)
        #expect(instructions.contains("in language is"))
        #expect(instructions.contains("Quiet urgency, steady breath."))

        #expect(result.request.provider == .openAI)
        #expect(result.request.voiceID == "cedar")
        #expect(result.provenance.requestedModel == "gpt-realtime-2.1")
        #expect(result.provenance.returnedModel == "gpt-realtime-2.1")
        #expect(result.provenance.apiVersion == "v1")
        #expect(result.provenance.endpoint == "realtime")
        #expect(result.provenance.requestID == "resp_123")
        #expect(result.provenance.modelTranscript == "Stay close. Do not look back.")
        #expect(result.provenance.usage["total_tokens"] == 42)
        #expect(result.recordedAt == fixedDate)
        #expect(result.audioFormat.sampleRate == 24000)
        #expect(result.audioFormat.channels == 1)
        #expect(result.audioFormat.codecName == "pcm_s16le")
        #expect(result.audioData.prefix(4) == Data("RIFF".utf8))
        #expect(result.sha256.count == 64)
    }

    @Test func openAIRefusesMiniAndSilentFallbackModels() async throws {
        let clientWithoutNetwork = VoiceCastingClient(
            keys: StaticKeyStore([.openai: "oa-secret-key"]),
            realtimeTransport: StubRealtimeTransport { _ in
                Issue.record("Mini model request should be rejected before opening a socket")
                throw URLError(.cancelled)
            }
        )
        let miniRequest = VoiceAuditionRequest(
            provider: .openAI,
            voiceID: "alloy",
            lines: ["Test line."],
            direction: "Dry studio.",
            requestedModel: "gpt-realtime-mini"
        )
        await #expect(throws: ConfigurationError.self) {
            _ = try await clientWithoutNetwork.audition(miniRequest)
        }

        let fallbackConnection = StubRealtimeConnection(messages: [
            #"{"type":"session.created","session":{"model":"gpt-realtime-mini-2026"}}"#,
        ])
        let fallbackClient = VoiceCastingClient(
            keys: StaticKeyStore([.openai: "oa-secret-key"]),
            realtimeTransport: StubRealtimeTransport { _ in fallbackConnection }
        )
        let fullRequest = VoiceAuditionRequest(
            provider: .openAI,
            voiceID: "alloy",
            lines: ["Test line."],
            direction: "Dry studio."
        )
        await #expect(throws: ModelError.self) {
            _ = try await fallbackClient.audition(fullRequest)
        }
    }

    @Test func geminiUsesFlashTTSInteractionsAndSanitizesErrorKeys() async throws {
        let wav = VoiceWAV.encodePCM16Mono(Self.sinePCM16(), sampleRate: 24000)
        let transport = StubHTTPTransport { request in
            #expect(request.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/interactions")
            #expect(request.value(forHTTPHeaderField: "x-goog-api-key") == "gem-secret-key")
            let body = try #require(request.httpBody)
            let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
            #expect(json["model"] as? String == "gemini-3.8-flash-tts")
            #expect(json["store"] as? Bool == false)
            let genConfig = try #require(json["generation_config"] as? [String: Any])
            let speechConfig = try #require(genConfig["speech_config"] as? [[String: Any]])
            #expect(speechConfig.first?["voice"] as? String == "Zephyr")
            #expect(speechConfig.first?["language"] as? String == "is")
            let reply: [String: Any] = [
                "id": "inter_456",
                "model": "gemini-3.8-flash-tts",
                "usage": ["total_tokens": 99],
                "outputs": [
                    ["type": "audio", "data": wav.base64EncodedString()],
                ],
            ]
            return try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: reply))
        }
        let client = VoiceCastingClient(
            keys: StaticKeyStore([.google: "gem-secret-key"]),
            transport: transport
        )
        let result = try await client.audition(VoiceAuditionRequest(
            provider: .gemini,
            voiceID: "Zephyr",
            lines: ["Check the horizon."],
            direction: "Calm and measured.",
            language: "is"
        ))
        #expect(result.audioData == wav)
        #expect(result.provenance.requestedModel == "gemini-3.8-flash-tts")
        #expect(result.provenance.returnedModel == "gemini-3.8-flash-tts")
        #expect(result.provenance.apiVersion == "v1beta")
        #expect(result.provenance.endpoint == "interactions")
        #expect(result.provenance.requestID == "inter_456")
        #expect(result.provenance.usage["total_tokens"] == 99)

        let failing = VoiceCastingClient(
            keys: StaticKeyStore([.google: "gem-secret-key"]),
            transport: StubHTTPTransport { _ in
                HTTPResponse(status: 403, body: Data("denied for gem-secret-key".utf8))
            }
        )
        do {
            _ = try await failing.audition(VoiceAuditionRequest(
                provider: .gemini,
                voiceID: "Zephyr",
                lines: ["Check the horizon."],
                direction: "Calm."
            ))
            Issue.record("Expected HTTP error")
        } catch let error as ModelError {
            #expect(!error.localizedDescription.contains("gem-secret-key"))
            #expect(error.localizedDescription.contains("[private]"))
        }
    }

    @Test func grokIsSentTheWordsWithoutADirectionAndChargesForThemAlone() async throws {
        let wav = VoiceWAV.encodePCM16Mono(Self.sinePCM16())
        let sent = Mutex<URLRequest?>(nil)
        let client = VoiceCastingClient(
            keys: StaticKeyStore([.xai: "xai-secret-key"]),
            transport: StubHTTPTransport { request in
                sent.withLock { $0 = request }
                return HTTPResponse(status: 200, headers: ["x-request-id": "req_9"], body: wav)
            }
        )
        let request = VoiceAuditionRequest(
            provider: .grok, voiceID: "eve", lines: ["Stay close. ", "[pause] Go."], direction: "Quiet.",
            language: "en"
        )
        let result = try await client.audition(request)

        let wire = try #require(sent.withLock { $0 })
        #expect(wire.url?.absoluteString == "https://api.grok.com/v1/tts")
        #expect(wire.value(forHTTPHeaderField: "Authorization") == "Bearer xai-secret-key")
        let sentBody = try #require(wire.httpBody)
        let body = try #require(JSONSerialization.jsonObject(with: sentBody) as? [String: Any])
        #expect(Set(body.keys) == ["text", "voice_id", "language", "output_format"])
        #expect(body["text"] as? String == "Stay close.\n\n[pause] Go.")
        #expect(body["voice_id"] as? String == "eve")
        #expect((body["output_format"] as? [String: Any])?["codec"] as? String == "wav")
        #expect(result.audioData == wav)
        #expect(result.provenance.requestID == "req_9")
        // Fifteen dollars for a million characters of the words, whatever the recording's length.
        let characters = Double("Stay close.\n\n[pause] Go.".count)
        #expect(request.mostUSD == characters * 15 / 1_000_000)
        #expect(request.estimatedUSD(seconds: 60) == request.mostUSD)
    }
}
