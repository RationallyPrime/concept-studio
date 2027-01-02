import ConceptCore
import Foundation
import ImageIO
import UniformTypeIdentifiers

struct BoundaryDecision: Decodable, Equatable, Identifiable {
    let id = UUID()
    var detail: String
    var decision: String

    private enum CodingKeys: String, CodingKey {
        case detail, decision
    }

    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "detail": .object(["type": .string("string")]),
            "decision": .object(["type": .string("string")]),
        ]),
        "required": .array([.string("detail"), .string("decision")]),
        "additionalProperties": .bool(false),
    ])
}

struct BoundaryDraft: Decodable {
    var learn: [String]
    var describe: [String]
    var decisions: [BoundaryDecision]
    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "learn": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            "describe": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            "decisions": .object(["type": .string("array"), "items": BoundaryDecision.schema]),
        ]),
        "required": .array(["learn", "describe", "decisions"].map(JSONValue.string)),
        "additionalProperties": .bool(false),
    ])
}

struct MappingLocator: Decodable {
    let trigger: String
    let locator: String
    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object([
            "trigger": .object(["type": .string("string")]),
            "locator": .object(["type": .string("string")]),
        ]),
        "required": .array([.string("trigger"), .string("locator")]),
        "additionalProperties": .bool(false),
    ])
}

struct MappingDraft: Decodable {
    let locators: [MappingLocator]
    static let schema: JSONValue = .object([
        "type": .string("object"),
        "properties": .object(["locators": .object(["type": .string("array"), "items": MappingLocator.schema])]),
        "required": .array([.string("locators")]), "additionalProperties": .bool(false),
    ])

    func mapping(allowed: Set<String>) -> Job.Mapping {
        var mapping = Job.Mapping()
        for entry in locators where allowed.contains(entry.trigger) && !entry.locator.isEmpty {
            mapping[entry.trigger] = entry.locator
        }
        return mapping
    }
}

struct StudioAssistant {
    /// Longest side of the thumbnail sent for each photo; enough to judge framing, clothing,
    /// background and obvious quality problems.
    static let critiqueThumbnailPixels = 512

    let endpoint: ResolvedEndpoint
    let demo: Bool

    /// A small JPEG of the picture, for a model to look at.
    static func thumbnail(_ url: URL, maxPixels: Int = critiqueThumbnailPixels) throws -> UserContent {
        try thumbnail(
            CGImageSourceCreateWithURL(url as CFURL, nil), name: url.lastPathComponent, maxPixels: maxPixels
        )
    }

    static func thumbnail(_ data: Data, name: String, maxPixels: Int) throws -> UserContent {
        try thumbnail(CGImageSourceCreateWithData(data as CFData, nil), name: name, maxPixels: maxPixels)
    }

    private static func thumbnail(_ source: CGImageSource?, name: String, maxPixels: Int) throws -> UserContent {
        let options = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary
        guard let source, let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else {
            throw StudioError.message("\(name) could not be read. Remove it or import another copy.")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { throw StudioError.message("A smaller copy of \(name) could not be prepared.") }
        CGImageDestinationAddImage(
            destination,
            image,
            [kCGImageDestinationLossyCompressionQuality: 0.7] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("A smaller copy of \(name) could not be prepared.")
        }
        return .image(data: output as Data, mediaType: "image/jpeg")
    }

    func proposeMapping(image: URL, references: [String: URL], concepts: [Concept]) async throws -> Job.Mapping {
        if demo {
            return Job.Mapping(concepts.map { ($0.trigger, "the person shown in the prepared demo photograph") })
        }
        let stage = StructuredStage<MappingDraft>(
            name: "mapping proposal", endpoint: endpoint, schemaName: "MappingDraft", schema: MappingDraft.schema
        )
        var content: [UserContent] =
            [.text("Concept definitions: " + JSONValue.array(concepts.map(\.jsonValue)).pythonDumps())]
        for (trigger, url) in references.sorted(by: { $0.key < $1.key }) {
            try content += [
                .text("Reference for \(trigger):"),
                Self.thumbnail(url, maxPixels: MappingRequests.tilePixels),
            ]
        }
        try content += [.text("Exact selected training target:"), Self.image(image)]
        let reply = try await stage.run(
            instructions: "Locate the configured concepts in the target. Use references for person identity "
                + "and object or character design; do not assign a person from biography or a name. "
                + "For style, identify the whole target or the declared region; no face is required. "
                + "For motion, identify the performer and observed temporal segment, using only actual video evidence. "
                + "Return a short locator for each clearly present concept, using position or scene context. "
                + "Omit uncertain or absent matches. This is a proposal the user must confirm.",
            messages: [.user(content)]
        )
        return reply.output.mapping(allowed: Set(concepts.map(\.trigger)))
    }

    static func adviceContent(_ url: URL) async throws -> [UserContent] {
        guard Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) else { return try [thumbnail(url)] }
        let frames = try await MediaEditor.frames(url: url, count: 3)
        var content: [UserContent] =
            [.text("Sparse preview frames only. Audio is uninspected; do not infer movement between frames.")]
        for frame in frames {
            content.append(.text("Clip-relative time: \(String(format: "%.2f", frame.seconds)) seconds"))
            let data = try MediaEditor.png(frame.image)
            let encoded = try Images.providerImage(data, suffix: ".png")
            content.append(.image(data: encoded.data, mediaType: encoded.mediaType))
        }
        return content
    }

    private static func image(_ url: URL) throws -> UserContent {
        try MediaInput.content(data: Data(contentsOf: url), suffix: Sources.suffix(of: url.lastPathComponent))
    }
}
