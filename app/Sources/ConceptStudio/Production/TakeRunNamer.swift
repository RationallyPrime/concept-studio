import ConceptCore
import Foundation

struct TakeRunNamer: Sendable {
    static let timeout: Duration = .seconds(3)

    private static let haiku = "claude-haiku-5-5"
    private static let qualifiedHaiku = "anthropic/claude-haiku-5.5"
    private static let providers: [(provider: Provider, kind: String, model: String?)] = [
        (.openrouter, "openrouter", qualifiedHaiku),
        (.gateway, "gateway/anthropic", haiku),
        (.vercel, "vercel", qualifiedHaiku),
        (.anthropic, "anthropic", haiku),
        (.google, "google", "gemini-4-hydrogen"),
        (.openai, "openai", nil),
    ]

    let keys: any KeyStore
    let chatGPT: ChatGPTAccounts
    var transport: any HTTPStreamingTransport = URLSessionTransport()
    var waitForDeadline: @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
        try await Task.sleep(until: deadline, clock: .continuous)
    }

    func name(for shotText: String) async -> String? {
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
        var iterator = results.makeAsyncIterator()
        return await iterator.next() ?? nil
    }

    /// Tries each access in the owner's order until one returns a name: an access that is unavailable,
    /// or whose call fails or returns no usable name, hands over to the next within the same deadline.
    private func generate(for shotText: String) async throws -> String? {
        if let endpoint = await chatGPTEndpoint(), let name = try? await name(for: shotText, using: endpoint) {
            return name
        }
        for route in Self.providers {
            try Task.checkCancellation()
            guard let endpoint = await keyEndpoint(route) else { continue }
            if let name = try? await name(for: shotText, using: endpoint) { return name }
        }
        return nil
    }

    private func name(for shotText: String, using endpoint: ResolvedEndpoint) async throws -> String? {
        try Task.checkCancellation()
        let stage = StructuredStage<RunName>(
            name: "Run Name", endpoint: endpoint, schemaName: "RunName", schema: RunName.schema, retries: 0
        )
        let reply = try await stage.run(
            instructions: "Write a short, human run name of two to five words based on these shot fields.",
            messages: [.user(shotText)]
        )
        let words = reply.output.name.split(whereSeparator: \.isWhitespace)
        return (1 ... 5).contains(words.count) ? words.joined(separator: " ") : nil
    }

    private func chatGPTEndpoint() async -> ResolvedEndpoint? {
        guard let account = try? await chatGPT.accountForRunNaming(), account.isSignedIn, account.hasPlanPermission,
              let models = try? await chatGPT.listModels(accountID: account.id),
              let model = Self.smallestGPT(models.map(\.slug)) else { return nil }
        return await ResolvedEndpoint(client: ChatGPTModelClient(
            model: model, accessToken: chatGPT.tokenProvider(accountID: account.id), transport: transport
        ))
    }

    private func keyEndpoint(_ route: (provider: Provider, kind: String, model: String?)) async -> ResolvedEndpoint? {
        guard let key = try? keys.apiKey(for: route.provider)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !key.isEmpty else { return nil }
        // OpenRouter's public catalog also answers requests carrying a rejected key.
        if route.provider == .openrouter,
           await (try? transport.send(OpenRouterKeyInfo.request(for: key)).status) != 200 { return nil }
        guard let models = try? await ProviderModelCatalog.list(for: route.kind, apiKey: key, transport: transport),
              let model = route.model ?? Self.smallestGPT(models.map(\.id)),
              models.contains(where: { $0.id == model }) else { return nil }
        let gemini = route.provider == .google
        guard let spec = try? EndpointSpec(
            kind: route.kind, model: model, settings: ["max_tokens": .int(gemini ? 1024 : 256)]
        ) else { return nil }
        return try? Endpoints.resolve(
            spec, thinking: gemini ? .low : .none, keys: StaticKeyStore([route.provider: key]), transport: transport
        )
    }

    private static func smallestGPT(_ models: [String]) -> String? {
        let tiers = ["nano", "luna", "mini", "instant", "terra", "sol"]
        let specialized: Set<Substring> = ["codex", "cyber", "oss", "rosalind", "computer", "live"]
        let candidates = models.compactMap { id -> (id: String, rank: Int)? in
            let parts = Set(id.lowercased().split(separator: "-"))
            guard id.hasPrefix("gpt-"), parts.isDisjoint(with: specialized) else { return nil }
            let rank = tiers.firstIndex { parts.contains(Substring($0)) } ?? tiers.count
            return (id, rank)
        }
        return candidates.min { $0.rank < $1.rank }?.id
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
