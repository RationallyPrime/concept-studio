import ConceptCore
import Foundation
import PrevisCore

/// Where a search result leads.
enum SearchTarget: Equatable, Sendable {
    case scene(SceneID)
    /// The shot's Setup step, where its name and written fields are.
    case shot(SceneID, ShotID)
    /// The shot in Blockout, where its notes and spoken lines are.
    case blockout(SceneID, ShotID)
    /// The shot's Takes step, on one take when the words belong to one.
    case take(SceneID, ShotID, UUID?)
    /// A passage of the script. Nil for the title page.
    case passage(String?)
    case world(UUID)
    /// A caption in a training set. Nil names the set open in the window.
    case caption(adapter: UUID?, image: String)
}

enum SearchGroup: Int, CaseIterable, Sendable {
    case scenes, shots, takes, script, world, captions

    var title: String {
        switch self {
        case .scenes: "Scenes"
        case .shots: "Shots"
        case .takes: "Takes"
        case .script: "Script"
        case .world: "Cast & World"
        case .captions: "Captions"
        }
    }
}

/// One thing that can be found, with its words.
struct SearchDocument: Sendable {
    struct Field: Sendable {
        /// Said before the words in a result, such as “Rejected”.
        let label: String?
        let text: String
        fileprivate let plain: String
    }

    let target: SearchTarget
    let group: SearchGroup
    /// What it is, such as “Take” or “Person”.
    let kind: String
    /// Where it is, such as “Arrival › 1A”.
    let place: String
    let fields: [Field]

    /// Nil when there are no words to find.
    init?(
        _ target: SearchTarget, in group: SearchGroup, kind: String, place: String,
        fields: [(label: String?, text: String?)]
    ) {
        let found = fields.compactMap { label, text -> Field? in
            guard let text, !text.isBlank else { return nil }
            return Field(label: label, text: text, plain: Screenplay.plain(text))
        }
        guard !found.isEmpty else { return nil }
        self.target = target
        self.group = group
        self.kind = kind
        self.place = place
        self.fields = found
    }
}

struct SearchHit: Sendable {
    let document: SearchDocument
    private let words: SearchWords

    fileprivate init(_ document: SearchDocument, _ words: SearchWords) {
        self.document = document
        self.words = words
    }

    /// The words around the first match, with their label. Made when a result is shown, because a common word can
    /// have thousands of results.
    var excerpt: String {
        // The field that says the most of what was asked.
        let counts = document.fields.map { words.count(in: $0) }
        let best = document.fields[counts.firstIndex(of: counts.max() ?? 0) ?? 0]
        let excerpt = words.excerpt(of: best.text)
        return best.label.map { "\($0): \(excerpt)" } ?? excerpt
    }

    var target: SearchTarget {
        document.target
    }
}

/// What was read to be searched. It is held while the search is open and never written, so there is no index to fall
/// behind the film.
struct SearchCorpus: Sendable {
    var documents: [SearchDocument] = []
    /// Files, shots or training sets that could not be read, so their words are missing.
    var unread = 0

    /// Everything that says all the words, in any order and also as parts of words. Case, accents and the shape of
    /// quote marks don't matter. The results keep the film's order, group by group.
    func find(_ words: String) -> [SearchHit] {
        let wanted = SearchWords(words)
        guard !wanted.isEmpty else { return [] }
        return SearchGroup.allCases.flatMap { group in
            documents.lazy.filter { $0.group == group }.compactMap(wanted.hit)
        }
    }
}

struct SearchWords: Sendable {
    private let words: [String]

    init(_ text: String) {
        words = Screenplay.plain(text).split(whereSeparator: \.isWhitespace).map(String.init)
    }

    var isEmpty: Bool {
        words.isEmpty
    }

    fileprivate func hit(_ document: SearchDocument) -> SearchHit? {
        guard words.allSatisfy({ word in document.fields.contains { Self.says($0, word) } }) else { return nil }
        return SearchHit(document, self)
    }

    fileprivate func count(in field: SearchDocument.Field) -> Int {
        words.count { Self.says(field, $0) }
    }

    /// Both sides are already folded, so the letters are compared as they are.
    private static func says(_ field: SearchDocument.Field, _ word: String) -> Bool {
        field.plain.range(of: word, options: .literal) != nil
    }

    /// Where the words are in a text as it is written, for showing them in bold.
    func ranges(in text: String) -> [Range<String.Index>] {
        // Each quote mark is replaced by one character, so a place in `straight` is the same place in `text`.
        let straight = Screenplay.straight(text)
        return words.flatMap { word in
            var found: [Range<String.Index>] = []
            var rest = straight.startIndex ..< straight.endIndex
            while let range = straight.range(
                of: word, options: [.caseInsensitive, .diacriticInsensitive], range: rest,
                locale: Locale(identifier: "en_US_POSIX")
            ), !range.isEmpty {
                let start = text.index(text.startIndex, offsetBy: straight.distance(
                    from: straight.startIndex, to: range.lowerBound
                ))
                found.append(start ..< text.index(start, offsetBy: straight[range].count))
                rest = range.upperBound ..< straight.endIndex
            }
            return found
        }
    }

    fileprivate func excerpt(of text: String) -> String {
        let line = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let first = ranges(in: line).map(\.lowerBound).min() ?? line.startIndex
        let start = line.index(first, offsetBy: -40, limitedBy: line.startIndex) ?? line.startIndex
        let end = line.index(first, offsetBy: 100, limitedBy: line.endIndex) ?? line.endIndex
        return (start > line.startIndex ? "…" : "") + line[start ..< end] + (end < line.endIndex ? "…" : "")
    }
}
