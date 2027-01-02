import CryptoKit
import Foundation

/// A Fountain screenplay as it reads on the page. Studio never writes the file it came from.
struct Screenplay: Equatable, Sendable {
    enum Kind: String, Codable, Sendable {
        case heading, action, sound, character, dialogue, parenthetical, transition, lyric, centered
        case section, synopsis, note

        /// Spoken by the character named above it.
        var isSpeech: Bool {
            [.character, .dialogue, .parenthetical, .lyric].contains(self)
        }
    }

    struct Passage: Identifiable, Equatable, Sendable {
        /// Names this passage in this version of the file. After a rewrite the old ID finds nothing.
        let id: String
        let kind: Kind
        let text: String
        /// Where the passage starts in the file, counted from one.
        let line: Int
        var speaker: String?
        /// The scene heading it comes under. A heading comes under itself.
        var heading: Int?
    }

    struct TitleEntry: Equatable, Sendable {
        let key: String
        let lines: [String]
    }

    /// Changes with every byte of the file.
    let revision: String
    /// The file's own words, kept with the links so a later script can be compared with this one.
    let text: String
    let title: [TitleEntry]
    let passages: [Passage]

    init(data: Data) throws {
        guard let text = Self.decode(data) else {
            throw StudioError.message("This screenplay isn’t saved as UTF-8 text, so Studio can’t read it.")
        }
        self.init(text: text, revision: SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined())
    }

    init(text: String, revision: String) {
        var reader = FountainReader(text)
        reader.read()
        self.revision = revision
        self.text = text
        title = reader.title
        var heading: Int?
        passages = reader.found.enumerated().map { index, item in
            if item.kind == .heading { heading = index }
            return Passage(
                id: "\(revision.prefix(8))-\(item.line)", kind: item.kind, text: item.text, line: item.line,
                speaker: item.speaker, heading: heading
            )
        }
    }

    private static func decode(_ data: Data) -> String? {
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return String(data: data, encoding: .utf16)
        }
        return String(data: data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data, encoding: .utf8)
    }

    func index(of id: String) -> Int? {
        passages.firstIndex { $0.id == id }
    }

    func heading(of index: Int) -> Passage? {
        passages[index].heading.map { passages[$0] }
    }

    /// The passages under a scene heading, with the heading itself first.
    func passages(under heading: Int) -> [Int] {
        passages.indices.filter { passages[$0].heading == heading }
    }

    /// The name above a spoken passage, or the passage itself when nobody says it.
    func cue(of index: Int) -> Int {
        var first = index
        while first > 0, passages[first].kind.isSpeech, passages[first].kind != .character,
              passages[first - 1].kind.isSpeech {
            first -= 1
        }
        return first
    }

    /// Everything one character says before the page moves on, from the name above it.
    func speech(at index: Int) -> ClosedRange<Int> {
        guard passages[index].kind == .character else { return index ... index }
        var last = index
        while last + 1 < passages.count, passages[last + 1].kind.isSpeech, passages[last + 1].kind != .character {
            last += 1
        }
        return index ... last
    }

    /// Whole words first, so CAR finds the car and not a scarf. Case, accents and curly quotes don't matter.
    func search(_ words: String) -> [Int] {
        let wanted = Self.plain(words).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !wanted.isEmpty else { return [] }
        var whole: [Int] = []
        var part: [Int] = []
        for (index, passage) in passages.enumerated() {
            let text = Self.plain(passage.text)
            var start = text.startIndex
            var found = false
            while let range = text[start...].range(of: wanted) {
                found = true
                let before = range.lowerBound == text.startIndex ? nil : text[text.index(before: range.lowerBound)]
                let after = range.upperBound == text.endIndex ? nil : text[range.upperBound]
                let opens = !(wanted.first?.isWordPart ?? false) || !(before?.isWordPart ?? false)
                let closes = !(wanted.last?.isWordPart ?? false) || !(after?.isWordPart ?? false)
                if opens, closes {
                    whole.append(index)
                    break
                }
                start = text.index(after: range.lowerBound)
            }
            if found { part.append(index) }
        }
        return whole.isEmpty ? part : whole
    }

    static func straight(_ text: String) -> String {
        text.replacing("’", with: "'").replacing("‘", with: "'").replacing("“", with: "\"").replacing("”", with: "\"")
    }

    /// A text as a search compares it: no case, no accents, straight quote marks.
    static func plain(_ text: String) -> String {
        straight(text).folding(
            options: [.caseInsensitive, .diacriticInsensitive],
            locale: Locale(identifier: "en_US_POSIX")
        )
    }
}

private extension Character {
    var isWordPart: Bool {
        isLetter || isNumber
    }
}
