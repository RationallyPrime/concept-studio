import Foundation
import MCP

/// How the tools write what they answer.
enum AgentReply {
    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        // Addresses are full of slashes, which the encoder would otherwise escape.
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return try String(bytes: encoder.encode(value), encoding: .utf8) ?? ""
    }

    static func result(_ value: some Encodable) throws -> CallTool.Result {
        try .text(json(value))
    }

    /// Nothing was changed, and this says why and what is there now.
    static func refusal(_ refusal: Refusal) throws -> CallTool.Result {
        try CallTool.Result(content: [.text(json(refusal))], isError: true)
    }

    struct Refusal: Encodable {
        var saved = false
        let why: String
        var address: String?
        /// The version to give when saving again.
        var version: String?
        var now: String?
        var cut: FilmReading.Cut?
        var links: FilmReading.Links?
        var movedTrims: [String]?
    }
}

/// Two answers about the same thing, written as one object.
struct Merged<First: Encodable, Second: Encodable>: Encodable {
    let first: First
    let second: Second

    func encode(to encoder: any Encoder) throws {
        try first.encode(to: encoder)
        try second.encode(to: encoder)
    }
}

/// AI apps cap the size of a reply, and one that is too large is lost whole. What doesn't fit is named by its
/// address instead, to be read on its own.
struct ReplyRoom {
    static let characters = 800_000

    private var left: Int
    private(set) var leftOut: [String] = []

    /// The reply `write` makes, asked for again with less room until the whole of it fits, its addresses included.
    static func reply(
        within limit: Int = Self.characters, _ write: (inout Self) throws -> some Encodable
    ) throws -> String {
        var characters = limit
        while true {
            var room = Self(characters: characters)
            let reply = try AgentReply.json(write(&room))
            let over = reply.utf8.count - limit
            guard over > 0, characters > 0 else { return reply }
            characters = max(0, characters - over)
        }
    }

    init(characters: Int = Self.characters) {
        left = characters
    }

    /// The items from the front that still fit.
    mutating func keep<Item: Encodable>(_ items: [Item], address: (Item) -> String) throws -> [Item] {
        var kept = 0
        for item in items {
            let size = try AgentReply.json(item).utf8.count
            guard size <= left else { break }
            left -= size
            kept += 1
        }
        for item in items.dropFirst(kept) where !leftOut.contains(address(item)) {
            leftOut.append(address(item))
        }
        return Array(items.prefix(kept))
    }

    /// For a long run of small items, which is better named by what holds them.
    mutating func replaceLeftOut(after count: Int, with addresses: [String]) {
        var seen = Set(leftOut.prefix(count))
        leftOut = Array(leftOut.prefix(count)) + addresses.filter { seen.insert($0).inserted }
    }
}
