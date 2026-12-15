import ConceptCore
import Foundation

struct TakeRunNamer: Sendable {
    static let timeout: Duration = .seconds(3)

    let endpoint: @MainActor @Sendable () async throws -> ResolvedEndpoint
    var waitForDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void

    init(
        endpoint: @escaping @MainActor @Sendable () async throws -> ResolvedEndpoint,
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        }
    ) {
        self.endpoint = endpoint
        self.waitForDeadline = waitForDeadline
    }

    func name(for shotText: String) async -> String? {
        guard !Task.isCancelled else { return nil }
        let deadline = ContinuousClock.now + Self.timeout
        let (results, result) = AsyncStream<String?>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let request = Task {
            await result.yield(try? generate(for: shotText))
        }
        let timer = Task {
            try await waitForDeadline(deadline)
            result.yield(nil)
        }
        // Returning at the deadline does not depend on a provider acknowledging cancellation.
        defer {
            result.finish()
            request.cancel()
            timer.cancel()
        }
        return await withTaskCancellationHandler {
            var iterator = results.makeAsyncIterator()
            return await iterator.next() ?? nil
        } onCancel: {
            request.cancel()
            timer.cancel()
            result.finish()
        }
    }

    /// Makes at most one attempt on the selected Prompt provider. Any error returns `nil` so the take
    /// keeps its local numbered name fallback and is never lost.
    private func generate(for shotText: String) async throws -> String? {
        try Task.checkCancellation()
        let resolved = try await endpoint()
        try Task.checkCancellation()
        let stage = StructuredStage<RunName>(
            name: "Run Name", endpoint: resolved, schemaName: "RunName", schema: RunName.schema, retries: 0
        )
        let reply = try await stage.run(
            instructions: "Write a short, human run name of two to five words based on these shot fields.",
            messages: [.user(shotText)]
        )
        let words = reply.output.name.split(whereSeparator: \.isWhitespace)
        return (1 ... 5).contains(words.count) ? words.joined(separator: " ") : nil
    }

    private struct RunName: Decodable {
        let name: String

        static let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object(["name": .object(["type": .string("string")])]),
            "required": .array([.string("name")]),
            "additionalProperties": .bool(false),
        ])
    }
}
