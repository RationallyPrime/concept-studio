import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// A lab that answers every Claude or Gemini request from the words it was sent, and keeps what it was sent.
actor StandInLab: HTTPStreamingTransport {
    struct Request {
        var instructions = ""
        /// Every text of the conversation, in order.
        var texts: [String] = []
        /// What came with the texts.
        var media: [Media] = []
        /// The form of the answer.
        var schema: JSONValue?

        var words: String {
            texts.joined(separator: "\n\n")
        }
    }

    struct Media: Equatable {
        /// Such as “image/png”.
        let type: String
        let data: Data
    }

    private(set) var asked: [Request] = []
    private let answer: @Sendable (Request) async throws -> String

    var requests: [String] {
        asked.map(\.words)
    }

    init(_ answer: @escaping @Sendable (String) -> String) {
        self.answer = { answer($0.words) }
    }

    init(reading answer: @escaping @Sendable (Request) async throws -> String) {
        self.answer = answer
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let body = try JSONValue(parsing: #require(request.httpBody))
        let isGemini = body.objectValue?["contents"] != nil
        var read = Request()
        read.instructions = body.objectValue?["system"]?.stringValue ?? ""
        Self.read(body.objectValue?[isGemini ? "contents" : "messages"] ?? .null, into: &read)
        read.schema = body.objectValue?["output_config"]?.objectValue?["format"]?.objectValue?["schema"]
        asked.append(read)
        let text = try await JSONValue.string(answer(read)).pythonDumps()
        let reply = isGemini ? #"{"candidates":[{"content":{"parts":[{"text":\#(text)}]},"finishReason":"STOP"}]}"#
            : #"{"content":[{"type":"text","text":\#(text)}],"stop_reason":"end_turn"}"#
        return HTTPResponse(status: 200, body: Data(reply.utf8))
    }

    private static func read(_ value: JSONValue, into request: inout Request) {
        if let list = value.arrayValue { list.forEach { read($0, into: &request) } }
        guard let object = value.objectValue else { return }
        if let text = object["text"]?.stringValue { request.texts.append(text) }
        if let type = object["media_type"]?.stringValue ?? object["mimeType"]?.stringValue {
            let data = object["data"]?.stringValue.flatMap { Data(base64Encoded: $0) }
            request.media.append(Media(type: type, data: data ?? Data()))
        }
        for key in ["content", "parts", "source", "inlineData"] {
            if let inner = object[key] { read(inner, into: &request) }
        }
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let reply = try await send(request)
        return HTTPStreamResponse(status: reply.status, body: AsyncThrowingStream {
            $0.yield(reply.body)
            $0.finish()
        })
    }
}

@MainActor
extension StudioSession {
    /// A session that reaches every film job's model through one account.
    static func withLab(
        _ account: ModelAccount = .anthropic, film: ProductionProject? = nil,
        preferences: UserDefaults = isolatedPreferences()
    ) -> StudioSession {
        let session = makeTestSession(
            preferences: preferences, secrets: MemorySecretStore(["anthropic": "k", "google": "k"])
        )
        session.choosePromptModel(account)
        if let film {
            session.production = film
            session.workspace = .production(film.id)
        }
        return session
    }
}
