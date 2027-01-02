import Foundation

public enum VoiceCastingProvider: String, CaseIterable, Codable, Identifiable, Sendable {
    case gemini = "Gemini"
    case grok = "Grok"
    case openAI = "OpenAI"
    case local = "Local"

    public static let remoteProviders: [Self] = [.gemini, .grok, .openAI]
    public static let openAIModel = "gpt-realtime-2.1"
    public static let geminiModel = "gemini-3.8-flash-tts"
    /// xAI's speech service takes no model name. This is its name in xAI's list of models.
    public static let grokModel = "text-to-speech"

    public var id: String {
        rawValue
    }

    public var displayName: String {
        rawValue
    }

    public var requestedModel: String? {
        switch self {
        case .openAI: Self.openAIModel
        case .gemini: Self.geminiModel
        case .grok: Self.grokModel
        case .local: nil
        }
    }

    public var apiVersion: String? {
        switch self {
        case .openAI, .grok: "v1"
        case .gemini: "v1beta"
        case .local: nil
        }
    }

    public var endpointName: String? {
        switch self {
        case .openAI: "realtime"
        case .gemini: "interactions"
        case .grok: "tts"
        case .local: nil
        }
    }

    public var keyProvider: Provider? {
        switch self {
        case .openAI: .openai
        case .gemini: .google
        case .grok: .xai
        case .local: nil
        }
    }

    /// Whether a written direction is sent. Grok is steered only by tags inside the lines.
    public var takesDirection: Bool {
        self != .grok
    }

    /// What to say before a line is sent to this lab. Nil when there is nothing to add.
    public var limits: String? {
        guard self == .grok else { return nil }
        return "Grok takes no written direction, so none is sent. Tags such as [pause] or <whisper> in the lines "
            + "change the delivery. Give the language as a code such as en, es-ES or pt-BR, or auto."
    }

    public static func parse(_ value: String) -> Self {
        switch value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "openai", "open_ai": .openAI
        case "gemini", "google": .gemini
        case "grok", "xai": .grok
        default: .local
        }
    }
}

public struct VoiceCatalogEntry: Identifiable, Codable, Hashable, Sendable {
    public let provider: VoiceCastingProvider
    public let voiceID: String

    public init(provider: VoiceCastingProvider, voiceID: String) {
        self.provider = provider
        self.voiceID = voiceID
    }

    public var id: String {
        Self.key(provider: provider, voiceID: voiceID)
    }

    public static func key(provider: VoiceCastingProvider, voiceID: String) -> String {
        "\(provider.rawValue):\(voiceID)"
    }

    public static func parse(key: String) -> Self? {
        guard let colon = key.firstIndex(of: ":") else { return nil }
        let providerRaw = String(key[..<colon])
        let voiceID = String(key[key.index(after: colon)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !voiceID.isEmpty else { return nil }
        return Self(provider: VoiceCastingProvider.parse(providerRaw), voiceID: voiceID)
    }
}

public enum VoiceCatalog {
    public static let openAIVoices: [String] = [
        "alloy", "ash", "ballad", "coral", "echo", "sage", "shimmer", "verse", "marin", "cedar",
    ]

    public static let geminiVoices: [String] = [
        "Zephyr", "Puck", "Charon", "Kore", "Fenrir", "Leda", "Orus", "Aoede", "Callirrhoe", "Autonoe",
        "Enceladus", "Iapetus", "Umbriel", "Algieba", "Despina", "Erinome", "Algenib", "Rasalgethi",
        "Laomedeia", "Achernar", "Alnilam", "Schedar", "Gacrux", "Pulcherrima", "Achird",
        "Zubenelgenubi", "Vindemiatrix", "Sadachbia", "Sadaltager", "Sulafat",
    ]

    /// https://docs.grok.com/developers/rest-api-reference/inference/voice, "List voices".
    public static let grokVoices: [String] = [
        "altair", "ara", "atlas", "carina", "castor", "celeste", "cosmo", "eve", "helios", "helix", "iris", "kepler",
        "leo", "lumen", "luna", "lux", "naksh", "orion", "perseus", "rex", "rigel", "sal", "sirius", "ursa",
        "zagan", "zenith",
    ]

    /// Lab by lab, in the alphabetical order of their names.
    public static let builtIn: [VoiceCatalogEntry] =
        geminiVoices.map { VoiceCatalogEntry(provider: .gemini, voiceID: $0) }
            + grokVoices.map { VoiceCatalogEntry(provider: .grok, voiceID: $0) }
            + openAIVoices.map { VoiceCatalogEntry(provider: .openAI, voiceID: $0) }
}

public struct VoiceAudioMetadata: Codable, Equatable, Sendable {
    public var codecName: String
    public var fileExtension: String
    public var sampleRate: Int
    public var channels: Int
    public var durationSeconds: Double
    public var integratedLUFS: Double?
    public var peakDBFS: Double?

    public init(
        codecName: String,
        fileExtension: String,
        sampleRate: Int,
        channels: Int,
        durationSeconds: Double,
        integratedLUFS: Double? = nil,
        peakDBFS: Double? = nil
    ) {
        self.codecName = codecName
        self.fileExtension = fileExtension
        self.sampleRate = sampleRate
        self.channels = channels
        self.durationSeconds = durationSeconds
        self.integratedLUFS = integratedLUFS
        self.peakDBFS = peakDBFS
    }
}

public struct VoiceAuditionRequest: Equatable, Sendable {
    public var provider: VoiceCastingProvider
    public var voiceID: String
    public var lines: [String]
    public var direction: String
    public var language: String
    public var requestedModel: String

    /// The words that are spoken, a paragraph for each line.
    public var spokenText: String {
        lines.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
            .joined(separator: "\n\n")
    }

    public init(
        provider: VoiceCastingProvider,
        voiceID: String,
        lines: [String],
        direction: String,
        language: String = "en",
        requestedModel: String? = nil
    ) {
        self.provider = provider
        self.voiceID = voiceID
        self.lines = lines
        self.direction = direction
        self.language = language
        self.requestedModel = requestedModel ?? provider.requestedModel ?? ""
    }
}

public struct VoiceAuditionProvenance: Codable, Equatable, Sendable {
    public var requestedModel: String
    public var returnedModel: String?
    public var apiVersion: String
    public var endpoint: String?
    public var requestID: String?
    public var modelTranscript: String?
    public var usage: [String: Int]

    public init(
        requestedModel: String,
        returnedModel: String? = nil,
        apiVersion: String,
        endpoint: String? = nil,
        requestID: String? = nil,
        modelTranscript: String? = nil,
        usage: [String: Int] = [:]
    ) {
        self.requestedModel = requestedModel
        self.returnedModel = returnedModel
        self.apiVersion = apiVersion
        self.endpoint = endpoint
        self.requestID = requestID
        self.modelTranscript = modelTranscript
        self.usage = usage
    }
}

public struct VoiceAuditionResult: Equatable, Sendable {
    public let audioData: Data
    public let sha256: String
    public let request: VoiceAuditionRequest
    public let provenance: VoiceAuditionProvenance
    public let recordedAt: Date
    public let audioFormat: VoiceAudioMetadata

    public init(
        audioData: Data,
        sha256: String,
        request: VoiceAuditionRequest,
        provenance: VoiceAuditionProvenance,
        recordedAt: Date,
        audioFormat: VoiceAudioMetadata
    ) {
        self.audioData = audioData
        self.sha256 = sha256
        self.request = request
        self.provenance = provenance
        self.recordedAt = recordedAt
        self.audioFormat = audioFormat
    }
}

public protocol VoiceRealtimeConnection: Sendable {
    func send(_ text: String) async throws
    func receive() async throws -> String
    func close() async
}

public protocol VoiceRealtimeTransport: Sendable {
    func connect(_ request: URLRequest) async throws -> any VoiceRealtimeConnection
}

public struct URLSessionRealtimeTransport: VoiceRealtimeTransport {
    private let timeout: TimeInterval

    public init(timeout: TimeInterval = 45) {
        self.timeout = timeout
    }

    public func connect(_ request: URLRequest) async throws -> any VoiceRealtimeConnection {
        var req = request
        req.timeoutInterval = timeout
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = timeout
        let delegate = RealtimeNoRedirectDelegate()
        let session = URLSession(configuration: configuration, delegate: delegate, delegateQueue: nil)
        let task = session.webSocketTask(with: req)
        task.maximumMessageSize = 16 * 1024 * 1024
        task.resume()
        return URLSessionRealtimeConnection(session: session, task: task)
    }
}

private final class RealtimeNoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest
    ) async -> URLRequest? {
        nil
    }
}

private final class URLSessionRealtimeConnection: VoiceRealtimeConnection, @unchecked Sendable {
    private let session: URLSession
    private let task: URLSessionWebSocketTask

    init(session: URLSession, task: URLSessionWebSocketTask) {
        self.session = session
        self.task = task
    }

    func send(_ text: String) async throws {
        try await task.send(.string(text))
    }

    func receive() async throws -> String {
        let message = try await task.receive()
        switch message {
        case let .string(text):
            return text
        case let .data(data):
            guard let text = String(data: data, encoding: .utf8) else {
                throw ModelError.malformedReply("OpenAI Realtime sent non-UTF-8 binary data.")
            }
            return text
        @unknown default:
            throw ModelError.malformedReply("Unsupported WebSocket message type from OpenAI Realtime.")
        }
    }

    func close() async {
        task.cancel(with: .normalClosure, reason: nil)
        session.invalidateAndCancel()
    }
}
