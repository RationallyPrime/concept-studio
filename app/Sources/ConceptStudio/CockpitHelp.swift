import ConceptCore
import Foundation

struct CockpitHelpContext: Sendable {
    let station: String
    let title: String
    let help: String
    let tip: String?
    private let settings: [String]

    init(station: H3CockpitStation, field: H3CockpitField? = nil, value: (H3CockpitField) -> JSONValue?) {
        self.station = station.title
        title = field?.label ?? station.title
        help = field?.help ?? station.summary
        tip = field?.tip
        settings = station.fields.compactMap { field in
            Self.shareableValue(for: field, value: value(field)).map { "\(field.label) = \($0)" }
        }
    }

    /// The preview and the provider receive the same limited context.
    var preview: String {
        var sections = [station + (title == station ? "" : " · " + title), help]
        if let tip { sections.append(tip) }
        if !settings.isEmpty { sections.append("Current settings\n" + settings.joined(separator: "\n")) }
        return sections.joined(separator: "\n\n")
    }

    private static func shareableValue(for field: H3CockpitField, value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch (field.kind, value) {
        case let (.integer, .int(number)), let (.decimal, .int(number)):
            return String(number)
        case let (.decimal, .double(number)) where number.isFinite:
            return String(number)
        case let (.toggle, .bool(isOn)), let (.branch, .bool(isOn)), let (.stage, .bool(isOn)):
            return isOn ? "On" : "Off"
        case let (.choice, .string(option)), let (.branch, .string(option)), let (.stage, .string(option)):
            return field.options?.contains(option) == true ? field.optionTitle(option) : nil
        default:
            return nil
        }
    }
}

private struct CockpitHelpReply: Decodable {
    let explanation: String

    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object(["explanation": .object(["type": .string("string")])]),
        "required": .array([.string("explanation")]),
        "additionalProperties": .bool(false),
    ])
}

extension StudioAssistant {
    func explainCockpit(_ context: CockpitHelpContext, question: String) async throws -> String {
        if demo { return [context.help, context.tip].compactMap(\.self).joined(separator: "\n\n") }
        let stage = StructuredStage<CockpitHelpReply>(
            name: "Cockpit help",
            endpoint: endpoint,
            schemaName: "CockpitHelp",
            schema: CockpitHelpReply.schema,
            retries: 0
        )
        let reply = try await stage.run(
            instructions: "Explain how the ConceptStudio Cockpit controls work. Use the supplied station help "
                + "and current settings to answer the user's question. Explain the practical tradeoffs and "
                + "leave choices to the user. Give a short plain-text explanation.",
            messages: [.user([.text(context.preview), .text(question)])]
        )
        let explanation = reply.output.explanation.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !explanation.isEmpty else { throw StudioError.message("The app agent returned an empty explanation.") }
        return explanation
    }
}

@MainActor
extension StudioSession {
    func askCockpitHelp(
        _ context: CockpitHelpContext,
        question: String,
        transport: any HTTPTransport = URLSessionTransport()
    ) async throws -> String {
        let question = question.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty else { throw StudioError.message("Enter a question before sending.") }

        // Use the configured account, separate from the project job's request overrides.
        let endpoint = try endpoint(
            for: .explainControl, settings: [:], baseURL: customBaseURL, transport: transport
        )
        return try await StudioAssistant(endpoint: endpoint, demo: demoMode)
            .explainCockpit(context, question: question)
    }
}
