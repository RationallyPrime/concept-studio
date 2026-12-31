// Errors shared across ConceptCore. Python counterpart: types.ConfigurationError plus the
// provider/transport failures pydantic-ai raised.

import Foundation

/// Anything the user got wrong: a bad job file, skill, profile, or endpoint spec.
public struct ConfigurationError: Error, Equatable, LocalizedError, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }

    public var errorDescription: String? {
        message
    }
}

/// A provider or transport failure while talking to a model.
public enum ModelError: Error, LocalizedError, Sendable {
    case http(status: Int, body: String)
    case transport(String)
    case malformedReply(String)
    case missingKey(Provider)

    public var errorDescription: String? {
        switch self {
        case let .http(status, body):
            switch status {
            case 401, 403:
                "The model provider refused the request (HTTP \(status)): \(Self.providerMessage(in: body)) "
                    + "Check that provider’s key in Settings."
            default: "HTTP \(status): \(Self.providerMessage(in: body))"
            }
        case let .transport(message): "Could not reach the model provider: \(message)"
        case let .malformedReply(message): "The model’s reply could not be read: \(message)"
        case let .missingKey(provider):
            "No \(provider.displayName) key is saved. Add it in Settings, then run again."
        }
    }

    /// Providers answer errors with a JSON body; the sentence inside it is what a person can act on.
    /// Anything else is shown as received.
    static func providerMessage(in body: String) -> String {
        let text = body.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let object = try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any] else {
            return text
        }
        let error = object["error"]
        let found = (error as? [String: Any])?["message"] as? String ?? error as? String
            ?? object["message"] as? String ?? object["detail"] as? String
        return found?.trimmingCharacters(in: .whitespacesAndNewlines) ?? text
    }
}

extension Provider {
    /// The name the provider goes by in Settings.
    var displayName: String {
        switch self {
        case .google: "Google Gemini"
        case .anthropic: "Anthropic"
        case .openai: "OpenAI"
        case .xai: "xAI"
        case .meta: "Meta"
        case .openrouter: "OpenRouter"
        case .vercel: "Vercel AI Gateway"
        case .gateway: "Pydantic AI Gateway"
        case .vllm: "custom server"
        }
    }
}

/// A Hugging Face Hub HTTP failure, optimistic-concurrency conflict, or unsupported dataset layout.
public enum HubError: Error, Equatable, LocalizedError, Sendable {
    case http(status: Int, body: String)
    case conflict(expected: String, actual: String?, message: String)
    case transport(String)
    case malformed(String)
    case unsupported(String)

    public var errorDescription: String? {
        switch self {
        case let .http(status, body): "HTTP \(status): \(body)"
        case let .conflict(_, _, message): message
        case let .transport(message): "transport: \(message)"
        case let .malformed(message): "malformed: \(message)"
        case let .unsupported(message): "unsupported: \(message)"
        }
    }
}
