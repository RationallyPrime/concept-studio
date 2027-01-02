import CryptoKit
import Foundation

public struct VoiceCastingClient: Sendable {
    private let keys: any KeyStore
    private let transport: any HTTPTransport
    private let realtimeTransport: any VoiceRealtimeTransport
    private let now: @Sendable () -> Date

    public init(
        keys: any KeyStore,
        transport: any HTTPTransport = URLSessionTransport(timeout: 95),
        realtimeTransport: any VoiceRealtimeTransport = URLSessionRealtimeTransport(),
        now: @escaping @Sendable () -> Date = Date.init
    ) {
        self.keys = keys
        self.transport = transport
        self.realtimeTransport = realtimeTransport
        self.now = now
    }

    public func availableProviders() throws -> [VoiceCastingProvider] {
        try VoiceCastingProvider.remoteProviders.filter { provider in
            guard let keyProvider = provider.keyProvider else { return false }
            let key = try keys.apiKey(for: keyProvider)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return !key.isEmpty
        }
    }

    public func audition(_ request: VoiceAuditionRequest) async throws -> VoiceAuditionResult {
        try Task.checkCancellation()
        let cleanedLines = request.lines
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleanedLines.isEmpty else {
            throw ConfigurationError("Enter at least one line to audition.")
        }
        let voice = request.voiceID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voice.isEmpty else {
            throw ConfigurationError("Choose a voice before auditioning.")
        }
        let direction = request.direction.trimmingCharacters(in: .whitespacesAndNewlines)
        let rawLanguage = request.language.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalized = VoiceAuditionRequest(
            provider: request.provider,
            voiceID: voice,
            lines: cleanedLines,
            direction: direction,
            language: rawLanguage.isEmpty ? "en" : rawLanguage,
            requestedModel: request.requestedModel
        )
        switch normalized.provider {
        case .openAI: return try await auditionOpenAI(normalized)
        case .gemini: return try await auditionGemini(normalized)
        case .grok: return try await auditionGrok(normalized)
        case .local:
            throw ConfigurationError("Local voices are imported from disk and do not call a remote provider.")
        }
    }

    // MARK: - OpenAI Realtime (full-size gpt-realtime-2.1 only)

    private struct RealtimeReply {
        let pcm: Data
        let transcript: String?
        let requestID: String?
        let usage: [String: Int]
    }

    private func auditionOpenAI(_ request: VoiceAuditionRequest) async throws -> VoiceAuditionResult {
        guard request.requestedModel == VoiceCastingProvider.openAIModel else {
            throw ConfigurationError(
                "OpenAI voice casting requires full-size \(VoiceCastingProvider.openAIModel) "
                    + "without Mini or fallback models."
            )
        }
        guard let key = try keys.apiKey(for: .openai)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            throw ModelError.missingKey(.openai)
        }
        var components = URLComponents(string: "wss://api.openai.com/v1/realtime")!
        components.queryItems = [URLQueryItem(name: "model", value: VoiceCastingProvider.openAIModel)]
        var wsRequest = URLRequest(url: components.url!)
        wsRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")

        let connection: any VoiceRealtimeConnection
        do {
            connection = try await realtimeTransport.connect(wsRequest)
        } catch {
            throw ModelError.transport(Self.sanitize(ProviderHTTP.describe(error), key: key))
        }
        defer { Task { await connection.close() } }

        let returnedModel = try await readOpenAISessionModel(connection, key: key)
        let payloadText = try Self.encodeJSONString(Self.openAIResponseCreatePayload(request))
        do {
            try await connection.send(payloadText)
        } catch {
            throw ModelError.transport(Self.sanitize(ProviderHTTP.describe(error), key: key))
        }

        let reply = try await collectOpenAIReply(connection, key: key)
        let wav = VoiceWAV.encodePCM16Mono(reply.pcm, sampleRate: 24000)
        let format = try VoiceWAV.inspect(wav)
        let provenance = VoiceAuditionProvenance(
            requestedModel: VoiceCastingProvider.openAIModel,
            returnedModel: returnedModel,
            apiVersion: "v1",
            endpoint: "realtime",
            requestID: reply.requestID,
            modelTranscript: reply.transcript,
            usage: reply.usage
        )
        return VoiceAuditionResult(
            audioData: wav,
            sha256: Self.sha256Hex(wav),
            request: request,
            provenance: provenance,
            recordedAt: now(),
            audioFormat: format
        )
    }

    private func readOpenAISessionModel(
        _ connection: any VoiceRealtimeConnection,
        key: String
    ) async throws -> String? {
        let sessionCreatedText = try await receiveRealtimeMessage(connection, key: key)
        let created = try parseJSONDictionary(sessionCreatedText, context: "OpenAI Realtime session.created")
        if created["type"] as? String == "error" {
            throw ModelError.http(status: 400, body: Self.realtimeErrorSummary(created, key: key))
        }
        let session = created["session"] as? [String: Any]
        let returnedModel = session?["model"] as? String
        try Self.validateOpenAIReturnedModel(returnedModel)
        return returnedModel
    }

    private func collectOpenAIReply(
        _ connection: any VoiceRealtimeConnection,
        key: String
    ) async throws -> RealtimeReply {
        var pcm = Data()
        var transcript = ""
        while true {
            try Task.checkCancellation()
            let messageText = try await receiveRealtimeMessage(connection, key: key)
            let event = try parseJSONDictionary(messageText, context: "OpenAI Realtime event")
            let type = event["type"] as? String ?? ""
            if type == "error" {
                throw ModelError.http(status: 400, body: Self.realtimeErrorSummary(event, key: key))
            }
            if type == "response.output_audio.delta", let delta = event["delta"] as? String,
               let chunk = Data(base64Encoded: delta) {
                pcm.append(chunk)
            } else if type == "response.output_audio_transcript.delta", let delta = event["delta"] as? String {
                transcript += delta
            } else if type == "response.done" {
                let response = event["response"] as? [String: Any] ?? [:]
                let status = response["status"] as? String ?? ""
                guard status == "completed", !pcm.isEmpty else {
                    let details = Self.sanitize(String(describing: response["status_details"] ?? status), key: key)
                    throw ModelError.malformedReply(
                        "OpenAI Realtime did not return completed audio (\(details.prefix(180)))."
                    )
                }
                return RealtimeReply(
                    pcm: pcm,
                    transcript: transcript.isEmpty ? nil : transcript,
                    requestID: response["id"] as? String,
                    usage: Self.flattenUsage(response["usage"])
                )
            }
        }
    }

    private func receiveRealtimeMessage(
        _ connection: any VoiceRealtimeConnection,
        key: String
    ) async throws -> String {
        do {
            return try await connection.receive()
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ModelError.transport(Self.sanitize(ProviderHTTP.describe(error), key: key))
        }
    }

    private static func validateOpenAIReturnedModel(_ returnedModel: String?) throws {
        guard let returned = returnedModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !returned.isEmpty else { return }
        let lower = returned.lowercased()
        let allowed = !lower.contains("mini")
            && (returned == VoiceCastingProvider.openAIModel
                || returned.hasPrefix("\(VoiceCastingProvider.openAIModel)-"))
        guard allowed else {
            throw ModelError.malformedReply(
                "OpenAI returned model '\(returned)' instead of full-size \(VoiceCastingProvider.openAIModel). "
                    + "Mini and fallback models are refused."
            )
        }
    }

    private static func openAIResponseCreatePayload(_ request: VoiceAuditionRequest) -> [String: Any] {
        let baseInstruction = "Perform ONLY the exact words supplied by the user in language \(request.language). "
            + "Do not add any introduction or reply."
        let instructions = request.direction.isEmpty
            ? baseInstruction : "\(baseInstruction) \(request.direction)"
        return [
            "type": "response.create",
            "response": [
                "output_modalities": ["audio"],
                "audio": [
                    "output": [
                        "voice": request.voiceID,
                        "format": ["type": "audio/pcm", "rate": 24000],
                    ],
                ],
                "instructions": instructions,
                "input": [
                    [
                        "type": "message",
                        "role": "user",
                        "content": [["type": "input_text", "text": request.spokenText]],
                    ],
                ],
            ],
        ]
    }

    // MARK: - Gemini Interactions TTS (gemini-3.8-flash-tts)

    private func auditionGemini(_ request: VoiceAuditionRequest) async throws -> VoiceAuditionResult {
        guard request.requestedModel == VoiceCastingProvider.geminiModel else {
            throw ConfigurationError("Gemini voice casting requires \(VoiceCastingProvider.geminiModel).")
        }
        guard let key = try keys.apiKey(for: .google)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            throw ModelError.missingKey(.google)
        }
        var urlRequest = URLRequest(url: URL(string: "https://generativelanguage.googleapis.com/v1beta/interactions")!)
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue(key, forHTTPHeaderField: "x-goog-api-key")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: Self.geminiPayload(request))

        let response = try await send(urlRequest, key: key)
        let root = try parseJSONDictionary(response.body, context: "Gemini Interactions TTS response")
        let returnedModel = root["model"] as? String
        try Self.validateGeminiReturnedModel(returnedModel)

        let audioParts = Self.findAudioParts(in: root)
        guard audioParts.count == 1, let encoded = audioParts[0]["data"] as? String,
              let wav = Data(base64Encoded: encoded) else {
            throw ModelError.malformedReply(
                "Gemini did not return a single audio clip (found \(audioParts.count))."
            )
        }
        let format = try VoiceWAV.inspect(wav)
        let provenance = VoiceAuditionProvenance(
            requestedModel: VoiceCastingProvider.geminiModel,
            returnedModel: returnedModel,
            apiVersion: "v1beta",
            endpoint: "interactions",
            requestID: root["id"] as? String,
            usage: Self.flattenUsage(root["usage"])
        )
        return VoiceAuditionResult(
            audioData: wav,
            sha256: Self.sha256Hex(wav),
            request: request,
            provenance: provenance,
            recordedAt: now(),
            audioFormat: format
        )
    }

    private static func validateGeminiReturnedModel(_ returnedModel: String?) throws {
        guard let returned = returnedModel?.trimmingCharacters(in: .whitespacesAndNewlines),
              !returned.isEmpty else { return }
        let allowed = returned == VoiceCastingProvider.geminiModel
            || returned.hasPrefix("\(VoiceCastingProvider.geminiModel)-")
        guard allowed else {
            throw ModelError.malformedReply(
                "Gemini returned model '\(returned)' instead of \(VoiceCastingProvider.geminiModel)."
            )
        }
    }

    private static func geminiPayload(_ request: VoiceAuditionRequest) -> [String: Any] {
        var textPart: [String: Any] = [
            "type": "text",
            "text": request.spokenText,
        ]
        if !request.direction.isEmpty {
            textPart["annotations"] = [
                ["type": "speech_metadata", "style": request.direction],
            ]
        }
        return [
            "model": VoiceCastingProvider.geminiModel,
            "input": [["type": "user_input", "content": [textPart]]],
            "response_format": ["type": "audio"],
            "generation_config": [
                "speech_config": [["voice": request.voiceID, "language": request.language]],
            ],
            "store": false,
        ]
    }

    private static func findAudioParts(in node: Any) -> [[String: Any]] {
        if let dict = node as? [String: Any] {
            if let data = dict["data"] as? String, looksLikeRIFFBase64(data) {
                return [dict]
            }
            return dict.values.flatMap { findAudioParts(in: $0) }
        }
        if let array = node as? [Any] {
            return array.flatMap { findAudioParts(in: $0) }
        }
        return []
    }

    private static func looksLikeRIFFBase64(_ text: String) -> Bool {
        guard text.count >= 56, let decoded = Data(base64Encoded: text), decoded.count >= 44 else { return false }
        return decoded.prefix(4) == Data("RIFF".utf8)
    }

    // MARK: - Grok text to speech

    private func auditionGrok(_ request: VoiceAuditionRequest) async throws -> VoiceAuditionResult {
        guard let key = try keys.apiKey(for: .xai)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else {
            throw ModelError.missingKey(.xai)
        }
        var urlRequest = URLRequest(url: OpenAIResponsesClient.xAIBaseURL.appendingPathComponent("tts"))
        urlRequest.httpMethod = "POST"
        urlRequest.setValue("application/json", forHTTPHeaderField: "Content-Type")
        urlRequest.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        urlRequest.httpBody = try JSONSerialization.data(withJSONObject: [
            "text": request.spokenText,
            "voice_id": request.voiceID,
            "language": request.language,
            // Without this the answer is an MP3.
            "output_format": ["codec": "wav", "sample_rate": 24000],
        ])

        let response = try await send(urlRequest, key: key)
        let format = try VoiceWAV.inspect(response.body)
        let provenance = VoiceAuditionProvenance(
            requestedModel: request.requestedModel,
            apiVersion: "v1",
            endpoint: "tts",
            requestID: response.headers["x-request-id"]
        )
        return VoiceAuditionResult(
            audioData: response.body,
            sha256: Self.sha256Hex(response.body),
            request: request,
            provenance: provenance,
            recordedAt: now(),
            audioFormat: format
        )
    }

    // MARK: - Helpers

    private func send(_ request: URLRequest, key: String) async throws -> HTTPResponse {
        let response: HTTPResponse
        do {
            response = try await transport.refusingRedirects().send(request)
        } catch let error as ModelError {
            throw error
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw ModelError.transport(Self.sanitize(ProviderHTTP.describe(error), key: key))
        }
        guard (200 ..< 300).contains(response.status) else {
            let body = Self.sanitize(ProviderHTTP.truncatedText(response.body), key: key)
            throw ModelError.http(status: response.status, body: String(body.prefix(320)))
        }
        return response
    }

    private func parseJSONDictionary(_ text: String, context: String) throws -> [String: Any] {
        try parseJSONDictionary(Data(text.utf8), context: context)
    }

    private func parseJSONDictionary(_ data: Data, context: String) throws -> [String: Any] {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ModelError.malformedReply("\(context) was not a JSON object.")
        }
        return obj
    }

    private static func encodeJSONString(_ object: [String: Any]) throws -> String {
        let data = try JSONSerialization.data(withJSONObject: object)
        guard let text = String(data: data, encoding: .utf8) else {
            throw ConfigurationError("Could not encode request payload as UTF-8.")
        }
        return text
    }

    private static func flattenUsage(_ raw: Any?) -> [String: Int] {
        guard let dict = raw as? [String: Any] else { return [:] }
        var result: [String: Int] = [:]
        for (key, value) in dict {
            if let number = value as? Int {
                result[key] = number
            } else if let nested = value as? [String: Any] {
                for (subKey, subVal) in nested {
                    if let number = subVal as? Int { result["\(key)_\(subKey)"] = number }
                }
            }
        }
        return result
    }

    private static func realtimeErrorSummary(_ event: [String: Any], key: String) -> String {
        if let error = event["error"] as? [String: Any], let message = error["message"] as? String {
            return String(sanitize(message, key: key).prefix(350))
        }
        return String(sanitize(String(describing: event["error"] ?? event), key: key).prefix(350))
    }

    private static func sanitize(_ text: String, key: String) -> String {
        guard !key.isEmpty else { return text }
        return text.replacingOccurrences(of: key, with: "[private]")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}
