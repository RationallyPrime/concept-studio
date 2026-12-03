import ConceptCore
import Foundation

struct H3CockpitFieldAddress: Codable, Hashable, Sendable {
    let node: String
    let input: String
    let widget: Int?

    init(node: String, input: String, widget: Int? = nil) {
        self.node = node
        self.input = input
        self.widget = widget
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.node == rhs.node && lhs.input == rhs.input
    }

    func hash(into hasher: inout Hasher) {
        hasher.combine(node)
        hasher.combine(input)
    }
}

enum H3CockpitFieldKind: String, Codable, Sendable {
    case text, multiline, integer, decimal, toggle, choice, shotPrompts, loras, image, video, audio, branch, stage
}

struct H3CockpitFieldCondition: Codable, Sendable {
    let field: String
    let values: [String]
    let exclude: Bool?

    func matches(_ value: JSONValue?) -> Bool {
        guard let value else { return false }
        let candidate: String
        switch value {
        case let .string(text): candidate = text
        case let .bool(enabled): candidate = String(enabled)
        default: return false
        }
        return values.contains(candidate) != (exclude == true)
    }
}

struct H3CockpitField: Codable, Sendable, Identifiable {
    let key: String?
    let label: String
    let section: String
    let kind: H3CockpitFieldKind
    let address: H3CockpitFieldAddress?
    let help: String
    let tip: String?
    let minimum: Double?
    let maximum: Double?
    let step: Double?
    let options: [String]?
    let allowsCustomOption: Bool?
    let conditions: [H3CockpitFieldCondition]?

    var id: String {
        key ?? address.map { "\($0.node).\($0.input)" } ?? label
    }
}

struct H3CockpitStation: Codable, Sendable, Identifiable {
    let id: String
    let title: String
    let summary: String
    let fields: [H3CockpitField]
}

struct H3CockpitCatalog: Codable, Sendable {
    let stations: [H3CockpitStation]

    var fields: [H3CockpitField] {
        stations.flatMap(\.fields)
    }

    static func load() throws -> Self {
        guard let url = Bundle.module.url(forResource: "station-fields", withExtension: "json", subdirectory: "Cockpit")
        else { throw StudioError.message("The Cockpit field catalog is missing from the app bundle.") }
        return try JSONDecoder().decode(Self.self, from: Data(contentsOf: url))
    }
}
