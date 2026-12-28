import MCP

// The arguments of each tool, and how they are described to the AI app.

struct ConnectorFilmArguments: Decodable {
    let film: String
}

struct ConnectorSceneArguments: Decodable {
    let film: String
    let scene: String
}

struct ConnectorScriptArguments: Decodable {
    let film: String
    let find: String?
    let passage: String?
    let heading: String?
    let scene: String?
    let shot: String?
    let wholeScript: Bool?
    let nearby: Int?

    enum CodingKeys: String, CodingKey {
        case film, find, passage, heading, scene, shot, nearby
        case wholeScript = "whole_script"
    }

    /// The same options Terminal takes.
    var options: [String] {
        let given = [
            ("--find", find), ("--passage", passage), ("--heading", heading), ("--scene", scene), ("--shot", shot),
            ("--nearby", nearby.map(String.init)),
        ]
        return given.flatMap { name, value in value.map { [name, $0] } ?? [] } + (wholeScript == true ? ["--all"] : [])
    }
}

struct ConnectorViewArguments: Decodable {
    let film: String
    let scene: String
    let shot: String
    let take: String
    let frames: [Int]?
}

struct ConnectorChooseArguments: Decodable {
    let film: String
    let scene: String
    let shot: String
    let take: String
    let revision: String
    let dryRun: Bool?
    let acceptMovedTrims: Bool?

    enum CodingKeys: String, CodingKey {
        case film, scene, shot, take, revision
        case dryRun = "dry_run"
        case acceptMovedTrims = "accept_moved_trims"
    }
}

struct ConnectorTrimArguments: Decodable {
    let film: String
    let scene: String
    let placement: String
    let inFrame: Int
    let outFrame: Int
    let revision: String
    let dryRun: Bool?

    enum CodingKeys: String, CodingKey {
        case film, scene, placement, revision
        case inFrame = "in_frame"
        case outFrame = "out_frame_exclusive"
        case dryRun = "dry_run"
    }
}

struct ConnectorExportArguments: Decodable {
    let film: String
    let scene: String?
    let codec: String?
    let subtitles: Bool?
}

extension StudioConnector {
    nonisolated static let film: Value = ["type": "string", "description": "A film ID from list_films."]
    nonisolated static let scene: Value = ["type": "string", "description": "A scene ID from inspect_film."]
    nonisolated static let shot: Value = ["type": "string", "description": "A shot ID from inspect_scene."]
    nonisolated static let take: Value = ["type": "string", "description": "A take ID from inspect_scene."]
    nonisolated static let revision: Value = [
        "type": "string",
        "description": "The scene's revision from inspect_scene. The call stops if the cut has changed.",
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
