import Foundation

/// Reads the Fountain screenplay format (fountain.io) into passages, one for each paragraph, cue or spoken line.
struct FountainReader {
    struct Found {
        var kind: Screenplay.Kind
        let text: String
        let line: Int
        var speaker: String?
    }

    private let lines: [String]
    private var next = 0
    private(set) var title: [Screenplay.TitleEntry] = []
    private(set) var found: [Found] = []

    init(_ text: String) {
        lines = Self.withoutBoneyard(text).split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map(String.init)
    }

    mutating func read() {
        readTitlePage()
        while next < lines.count {
            let line = trimmed(next)
            if line.isEmpty || line.count >= 3 && line.allSatisfy({ $0 == "=" }) {
                next += 1
            } else if !readMarked(line), !readSpeech(line) {
                readAction()
            }
        }
        // A name shouted on a line of its own is somebody being called, not a noise.
        let names = Set(found.compactMap(\.speaker))
        for index in found.indices where found[index].kind == .sound {
            if names.contains(found[index].text.trimmingCharacters(in: .punctuationCharacters)) {
                found[index].kind = .action
            }
        }
    }

    private func trimmed(_ index: Int) -> String {
        lines[index].trimmingCharacters(in: .whitespaces)
    }

    private func isBlank(_ index: Int) -> Bool {
        !lines.indices.contains(index) || trimmed(index).isEmpty
    }

    private mutating func add(_ kind: Screenplay.Kind, _ text: some StringProtocol, speaker: String? = nil) {
        found.append(Found(
            kind: kind, text: text.trimmingCharacters(in: .whitespaces), line: next + 1, speaker: speaker
        ))
        next += 1
    }

    // MARK: - One line at a time

    /// Headings, transitions and everything Fountain marks with a sign of its own.
    private mutating func readMarked(_ line: String) -> Bool {
        let alone = isBlank(next - 1) && isBlank(next + 1)
        if line.hasPrefix("#") {
            add(.section, line.drop { $0 == "#" })
        } else if line.hasPrefix("=") {
            add(.synopsis, line.dropFirst())
        } else if line.hasPrefix("[[") {
            readNote()
        } else if line.hasPrefix(">") {
            if line.count > 1, line.hasSuffix("<") {
                add(.centered, line.dropFirst().dropLast())
            } else { add(.transition, line.dropFirst()) }
        } else if line.hasPrefix("~") {
            add(.lyric, line.dropFirst())
        } else if let heading = heading(line) {
            add(.heading, heading)
        } else if alone, Self.isTransition(line) {
            add(.transition, line)
        } else { return false }
        return true
    }

    private func heading(_ line: String) -> String? {
        var text = line
        if line.hasPrefix("."), line.dropFirst().first?.isLetter == true || line.dropFirst().first?.isNumber == true {
            text.removeFirst()
        } else {
            guard isBlank(next - 1),
                  line.firstMatch(of: /^(INT\.?\/EXT|EXT\.?\/INT|INT|EXT|EST|I\/E)[. ]/.ignoresCase()) != nil
            else { return nil }
        }
        return text.replacing(/\s*#[^#]+#$/, with: "")
    }

    static func isTransition(_ line: String) -> Bool {
        guard line == line.uppercased() else { return false }
        return line.hasSuffix("TO:") || line.firstMatch(of: /^(FADE|DISSOLVE|CUT|SMASH CUT|MATCH CUT)\b/) != nil
    }

    /// A note runs to its ]], over empty lines too. One that is never closed ends at the first empty line, so a
    /// stray [[ can't hide the rest of the script.
    private mutating func readNote() {
        let first = next
        let blank = lines[(first + 1)...].firstIndex { $0.allSatisfy(\.isWhitespace) }
        var last = (blank ?? lines.count) - 1
        if let close = lines[first...].firstIndex(where: { $0.contains("]]") }) {
            let within = lines[first ... close].joined(separator: "\n").components(separatedBy: "]]")[0]
            if within.ranges(of: "[[").count == 1 { last = close }
        }
        next = last + 1
        let text = (first ... last).map(trimmed).joined(separator: "\n")
        let note = text.replacing("[[", with: "").replacing("]]", with: "")
        found.append(Found(kind: .note, text: note.trimmingCharacters(in: .whitespaces), line: first + 1))
    }

    // MARK: - Speech

    private mutating func readSpeech(_ line: String) -> Bool {
        guard isBlank(next - 1), !isBlank(next + 1), let speaker = Self.speaker(line) else { return false }
        let cue = line.hasPrefix("@") ? String(line.dropFirst()) : line
        add(.character, cue.hasSuffix("^") ? String(cue.dropLast()) : cue, speaker: speaker)
        var words: [String] = []
        var first = next
        while next < lines.count {
            let line = trimmed(next)
            // Two spaces on an empty line keep the same person talking.
            if line.isEmpty, lines[next].count < 2 { break }
            let aside = line.hasPrefix("(") && line.hasSuffix(")")
            if aside || line.hasPrefix("~") {
                say(&words, from: first, speaker)
                add(aside ? .parenthetical : .lyric, aside ? line[...] : line.dropFirst(), speaker: speaker)
                first = next
            } else {
                words.append(line)
                next += 1
            }
        }
        say(&words, from: first, speaker)
        return true
    }

    private mutating func say(_ words: inout [String], from line: Int, _ speaker: String) {
        let text = words.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty { found.append(Found(kind: .dialogue, text: text, line: line + 1, speaker: speaker)) }
        words = []
    }

    /// The name in a character cue, without (V.O.), (CONT’D) or the mark for two people talking at once.
    private static func speaker(_ line: String) -> String? {
        // One person, whichever way the writing app draws the apostrophe in their name.
        var name = Screenplay.straight(line.hasSuffix("^") ? String(line.dropLast()) : line)
        name = name.replacing(/\s*\([^)]*\)/, with: "").trimmingCharacters(in: .whitespaces)
        if name.hasPrefix("@") {
            name.removeFirst()
            return name.isEmpty ? nil : name
        }
        guard name.contains(where: \.isLetter), name == name.uppercased(), !name.hasPrefix("!"),
              !isTransition(name) else { return nil }
        return name
    }

    // MARK: - Action

    private mutating func readAction() {
        let first = next
        var text: [String] = []
        while !isBlank(next) {
            let line = trimmed(next)
            if !text.isEmpty, "#=>~".contains(line.prefix(1)) { break }
            text.append(line)
            next += 1
        }
        let forced = text.first?.hasPrefix("!") == true
        if forced { text[0].removeFirst() }
        let noise = text.count == 1 && !forced && Self.isSound(text[0])
        found.append(Found(kind: noise ? .sound : .action, text: text.joined(separator: "\n"), line: first + 1))
    }

    /// Fountain has no sound cues, so this follows how writers set them: SNAP. alone on a line, KNOCK KNOCK. or
    /// SOUND: a door. BLACK. and other words for the picture or the page are left as action.
    static func isSound(_ line: String) -> Bool {
        if line.firstMatch(of: /^(SOUND|SFX|FX)\s*:/) != nil { return true }
        guard line == line.uppercased() else { return false }
        let words = Set(line.split { !$0.isLetter && !$0.isNumber && $0 != "-" && $0 != "'" && $0 != "’" })
        guard let word = words.first, words.count == 1, word.contains(where: \.isLetter) else { return false }
        return !picture.contains(String(word))
    }

    private static let picture: Set = [
        "BEAT", "BLACK", "BLACKOUT", "CONTINUED", "CREDITS", "DARKNESS", "END", "FLASHBACK", "INTERMISSION", "LATER",
        "MONTAGE", "PAUSE", "SUPER", "TITLE", "TITLES", "WHITE",
    ]

    // MARK: - Before the first scene

    /// `Key: value` lines at the very top, up to the first empty line. A film that opens on FADE IN: has none.
    private mutating func readTitlePage() {
        guard let first = lines.first, let colon = first.firstIndex(of: ":"), !Self.isTransition(first),
              first[..<colon].allSatisfy({ $0.isLetter || $0 == " " }), heading(first) == nil,
              !Self.isSound(first) else { return }
        while !isBlank(next) {
            let line = lines[next]
            next += 1
            if line.first?.isWhitespace != true, let colon = line.firstIndex(of: ":") {
                let value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                title.append(.init(key: String(line[..<colon]), lines: value.isEmpty ? [] : [value]))
            } else if let last = title.popLast() {
                title.append(.init(key: last.key, lines: last.lines + [line.trimmingCharacters(in: .whitespaces)]))
            }
        }
    }

    /// Text between /* and */ is cut from the script. Its line breaks stay, so line numbers still match the file.
    private static func withoutBoneyard(_ text: String) -> String {
        text.replacing(/\/\*(?s:.*?)\*\//) { $0.output.filter(\.isNewline) }
    }
}
