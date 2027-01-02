@testable import ConceptCore

extension Endpoints {
    /// The endpoint for a `provider:model` text.
    static func resolve(
        _ spec: String, thinking: ThinkingLevel = .none, keys: any KeyStore,
        transport: any HTTPTransport = URLSessionTransport(), clipStills: ClipStills? = nil
    ) throws -> ResolvedEndpoint {
        try resolve(parseSpec(spec), thinking: thinking, keys: keys, transport: transport, clipStills: clipStills)
    }
}
