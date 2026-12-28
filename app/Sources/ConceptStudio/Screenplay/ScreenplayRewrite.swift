import Foundation

/// Finds the passages of an earlier script in a later one. A passage is placed only where the words and what
/// stands around them leave one answer. The rest is left for the director, with the places it could be.
struct ScreenplayRewrite {
    enum Doubt: Equatable {
        /// The words are gone, and other words stand where they were.
        case changed(now: Int)
        /// The same words are in the script, and nothing says that one of them is this one.
        case unclear([Int])
        case gone

        var candidates: [Int] {
            switch self {
            case let .changed(now): [now]
            case let .unclear(places): places
            case .gone: []
            }
        }
    }

    /// Where each earlier passage is now.
    private(set) var places: [Int: Int] = [:]
    private let old: [Screenplay.Passage]
    private let new: [Screenplay.Passage]
    private let oldKeys: [Key]
    private let newKeys: [Key]

    /// What makes two passages the same words by the same person. Writing apps add (CONT'D) and curl quotes on
    /// their own, so neither counts as a change.
    private struct Key: Hashable {
        let kind: Screenplay.Kind
        let text: String
        let speaker: String?

        init(_ passage: Screenplay.Passage) {
            kind = passage.kind
            speaker = passage.speaker
            let straight = Screenplay.straight(passage.text)
            text = passage.kind == .character
                ? straight.replacing(/\s*\(CONT'?D\.?\)/.ignoresCase(), with: "") : straight
        }
    }

    init(from old: Screenplay, to new: Screenplay) {
        self.old = old.passages
        self.new = new.passages
        oldKeys = old.passages.map(Key.init)
        newKeys = new.passages.map(Key.init)
        guard oldKeys != newKeys else {
            places = Dictionary(uniqueKeysWithValues: oldKeys.indices.map { ($0, $0) })
            return
        }
        fixSentences()
        matchBetween()
        joinToNext()
    }

    private static func once(_ keys: [Key], in range: Range<Int>) -> [Key: Int] {
        Dictionary(range.map { (keys[$0], [$0]) }, uniquingKeysWith: +).compactMapValues {
            $0.count == 1 ? $0[0] : nil
        }
    }

    // MARK: - Words that settle where they are by themselves

    /// A whole sentence that is in both scripts once is the same sentence, even in a scene that moved. One shouted
    /// word isn't, and neither is a heading: a new scene can be given an old name.
    private mutating func fixSentences() {
        let after = Self.once(newKeys, in: newKeys.indices)
        let pairs = Self.once(oldKeys, in: oldKeys.indices).compactMap { key, from in after[key].map { (from, $0) } }
        for (from, to) in pairs where isSentence(from) {
            places[from] = to
        }
        joinToNext()
        let sentences = places
        for (from, to) in pairs where oldKeys[from].kind == .heading && places[from] == nil {
            if sentences.contains(where: { old[$0].heading == from && new[$1].heading == to }) { places[from] = to }
        }
    }

    private func isSentence(_ index: Int) -> Bool {
        ![.heading, .character, .transition].contains(oldKeys[index].kind)
            && oldKeys[index].text.split(whereSeparator: \.isWhitespace).count >= 4
    }

    /// A heading, a name and how a line is said belong to what comes right under them.
    private mutating func joinToNext() {
        var taken = Set(places.values)
        for from in oldKeys.indices.reversed() where places[from] == nil {
            guard [.heading, .character, .parenthetical].contains(oldKeys[from].kind),
                  let next = places[from + 1], next > 0, newKeys[next - 1] == oldKeys[from],
                  taken.insert(next - 1).inserted else { continue }
            places[from] = next - 1
        }
    }

    // MARK: - Words that need their surroundings

    private mutating func matchBetween() {
        let taken = Set(places.values)
        let fixed = places.sorted { $0.key < $1.key }.map { (old: $0.key, new: $0.value) }
        // The start and the end of the script hold their place too.
        var last = (old: -1, new: -1)
        for next in fixed + [(old: oldKeys.count, new: newKeys.count)] {
            // Something fixed in between means that this stretch was moved or cut apart.
            if last.new < next.new, !(last.new + 1 ..< next.new).contains(where: taken.contains) {
                match(last.old + 1 ..< next.old, last.new + 1 ..< next.new)
            }
            last = next
        }
    }

    /// Between two fixed points, words that come once on both sides are fixed too, and so on inward. A repeated
    /// passage with nothing to tell it by is placed only when everything else leaves it one place.
    private mutating func match(_ before: Range<Int>, _ after: Range<Int>) {
        guard !before.isEmpty, !after.isEmpty else { return }
        let words = oldKeys[before]
        if let first = fit(before, in: Array(after)), let last = fit(before.reversed(), in: after.reversed()) {
            // Nothing was taken out. A passage is certain when it can't be any further up or down than it is.
            for (from, place) in first where last[from] == place {
                places[from] = place
            }
            return
        }
        let there = Self.once(newKeys, in: after)
        var pairs = Self.once(oldKeys, in: before).compactMap { key, from in there[key].map { (from, $0) } }
            .sorted { $0.0 < $1.0 }
        let strong = pairs.filter { isSentence($0.0) || oldKeys[$0.0].kind == .heading }
        if !strong.isEmpty {
            pairs = strong
        } else if words.contains(where: { $0.kind == .heading })
            || newKeys[after].contains(where: { $0.kind == .heading }) {
            // A stretch over several scenes says little about one word, unless it still touches a fixed point.
            pairs = pairs.filter { pair in
                pair == (before.lowerBound, after.lowerBound) || pair == (before.upperBound - 1, after.upperBound - 1)
            }
        }
        // Two that changed places leave nothing to measure the words between them by.
        guard !pairs.isEmpty, zip(pairs, pairs.dropFirst()).allSatisfy({ $0.1 < $1.1 }) else { return }
        var last = (before.lowerBound - 1, after.lowerBound - 1)
        for pair in pairs {
            places[pair.0] = pair.1
            match(last.0 + 1 ..< pair.0, last.1 + 1 ..< pair.1)
            last = pair
        }
        match(last.0 + 1 ..< before.upperBound, last.1 + 1 ..< after.upperBound)
    }

    /// Every passage in the first place it can have, one after another. Nil when they aren't all there.
    private func fit(_ passages: some Sequence<Int>, in places: [Int]) -> [Int: Int]? {
        var found: [Int: Int] = [:]
        var rest = places[...]
        for passage in passages {
            guard let next = rest.firstIndex(where: { newKeys[$0] == oldKeys[passage] }) else { return nil }
            found[passage] = rest[next]
            rest = rest[(next + 1)...]
        }
        return found
    }

    // MARK: - What the director is asked

    func doubt(about index: Int) -> Doubt {
        let taken = Set(places.values)
        let same = newKeys.indices.filter { newKeys[$0] == oldKeys[index] && !taken.contains($0) }
        if !same.isEmpty { return .unclear(same) }
        // The nearest passages that did find their place, and what is new between them.
        let above = stride(from: index - 1, through: 0, by: -1).first { places[$0] != nil }
        let below = (index + 1 ..< old.count).first { places[$0] != nil }
        let start = above.flatMap { places[$0] } ?? -1
        let end = below.flatMap { places[$0] } ?? new.count
        guard start < end else { return .gone }
        let between = (start + 1 ..< end).filter { !taken.contains($0) && newKeys[$0].kind == oldKeys[index].kind }
        let lost = ((above ?? -1) + 1 ..< (below ?? old.count)).filter {
            places[$0] == nil && oldKeys[$0].kind == oldKeys[index].kind
        }
        if between.count == lost.count, let place = lost.firstIndex(of: index) { return .changed(now: between[place]) }
        let words = Self.words(oldKeys[index].text)
        let closest = between.map { ($0, words.intersection(Self.words(newKeys[$0].text)).count) }
            .max { $0.1 < $1.1 }
        guard let closest, closest.1 * 2 >= words.count else { return .gone }
        return .changed(now: closest.0)
    }

    private static func words(_ text: String) -> Set<Substring> {
        Set(text.lowercased().split { !$0.isLetter && !$0.isNumber }.map { Substring($0) })
    }
}
