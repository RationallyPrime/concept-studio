import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// A lab that answers every Claude request from the words it was sent, and keeps those words.
actor StandInLab: HTTPStreamingTransport {
    private(set) var requests: [String] = []
    private let answer: @Sendable (String) -> String

    init(_ answer: @escaping @Sendable (String) -> String) {
        self.answer = answer
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let body = try JSONSerialization.jsonObject(with: #require(request.httpBody)) as? [String: Any]
        let turns = try #require(body?["messages"] as? [[String: Any]])
        let words = turns.flatMap { turn in
            (turn["content"] as? [[String: Any]])?.compactMap { $0["text"] as? String }
                ?? [turn["content"] as? String].compactMap(\.self)
        }.joined(separator: "\n\n")
        requests.append(words)
        let text = JSONValue.string(answer(words)).pythonDumps()
        return HTTPResponse(
            status: 200, body: Data(#"{"content":[{"type":"text","text":\#(text)}],"stop_reason":"end_turn"}"#.utf8)
        )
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
