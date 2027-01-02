import MCP

// The arguments of each tool, and how they are described to the AI app.

struct ConnectorReadArguments: Decodable {
    let film: String?
    let set: String?
    let at: String?
    let find: String?
}

struct ConnectorLookArguments: Decodable {
    let film: String?
    let set: String?
    let at: String
    let show: [Int]?
}

struct ConnectorSaveArguments: Decodable {
    let film: String?
    let set: String?
    let at: String
    let version: String
    let text: String?
    let passages: [String]?
    let targets: [String]?
}

struct ConnectorChooseArguments: Decodable {
    let film: String
    let at: String
    let version: String
    let dryRun: Bool?
    let acceptMovedTrims: Bool?

    enum CodingKeys: String, CodingKey {
        case film, at, version
        case dryRun = "dry_run"
        case acceptMovedTrims = "accept_moved_trims"
    }
}

struct ConnectorTrimArguments: Decodable {
    let film: String
    let at: String
    let version: String
    let inFrame: Int
    let outFrame: Int
    let dryRun: Bool?

    enum CodingKeys: String, CodingKey {
        case film, at, version
        case inFrame = "in_frame"
        case outFrame = "out_frame_exclusive"
        case dryRun = "dry_run"
    }
}

struct ConnectorExportArguments: Decodable {
    let film: String
    let at: String?
    let codec: String?
    let subtitles: Bool?
}

extension StudioConnector {
    nonisolated static let film: Value = ["type": "string", "description": "A film ID that read lists."]
    nonisolated static let set: Value = [
        "type": "string", "description": "A training set ID that read lists, instead of a film.",
    ]
    nonisolated static let address: Value = [
        "type": "string",
        "description": "Where in the film or set, as read names it, such as scenes/<scene>/shots/<shot>/text.",
    ]
    nonisolated static let version: Value = [
        "type": "string", "description": "The version you read. The call stops if it has changed since.",
    ]
    nonisolated static let cutVersion: Value = [
        "type": "string",
        "description": "The cut's version from read of the scene. The call stops if the cut has changed.",
    ]
    nonisolated static let dryRun: Value = [
        "type": "boolean", "description": "Show the resulting cut without saving it.",
    ]

    nonisolated static func schema(_ properties: [String: Value], optional: Set<String> = []) -> Value {
        [
            "type": "object", "properties": .object(properties), "additionalProperties": false,
            "required": .array(properties.keys.filter { !optional.contains($0) }.sorted().map { .string($0) }),
        ]
    }
}
