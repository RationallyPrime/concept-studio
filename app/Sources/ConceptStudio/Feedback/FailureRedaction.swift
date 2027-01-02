import ConceptCore
import Foundation

/// What a failure's text may carry to a model: the error, without keys, tokens, paths, addresses or the person's own
/// words. It takes out too much rather than too little, and the person reads the result before it is sent.
enum FailureRedaction {
    static let limit = 4000

    private static let removed = "[removed]"
    private static let end = #"(?=$|[\s:"',)\]\}])"#
    /// In order. An address is cut before paths are looked for, so its own path isn't read as a file's.
    private static let rules: [(String, String)] = [
        (#"(?i)\b(https?|wss?)://(?:[^/\s"'@]*@)?([^/\s"'?#]+)[^\s"']*"#, "$1://$2"),
        (#"[a-z0-9]+-\d+\.proxy\.runpod\.net"#, "[pod].proxy.runpod.net"),
        (#""(?:~|/|[A-Za-z]:\\)[^"\n]*""#, "\"[path]\""),
        (#"'(?:~|/|[A-Za-z]:\\)[^'\n]*'"#, "'[path]'"),
        (
            #"(?:~|(?<![\w.\]/])(?=/))/(?:[^/\n:"']+/)+(?:[^/\n:"'.]*\.\w{1,12}"# + end + #"|[^/\s:"',)\]\}]*)"#,
            "[path]"
        ),
        (#"[\w.+-]+@[\w-]+\.[\w.-]+"#, "[email]"),
        (#"(?i)[^\s/"'\[\]]+\.(png|jpe?g|heic|webp|gif|tiff?|mp4|mov|m4v|wav|mp3|m4a)\b"#, "[file]"),
        (#"\b(?=[A-Za-z0-9_\-]*\d)[A-Za-z0-9_\-]{24,}\b"#, "[id]"),
        // A prompt or caption echoed back by a worker, also when the text was cut off.
        (
            #"(?i)(["']?\w*(?:prompt|text|caption|description|direction|instruction|content|dialogue|script|lyrics)"#
                + #"\w*["']?\s*[:=]\s*\[?\s*)(?:"(?:[^"\\]|\\.)*"?|'(?:[^'\\]|\\.)*'?)"#,
            "$1\"[removed]\""
        ),
    ]

    static func clean(_ text: String, removing own: [String]) -> String {
        var clean = ShotPromptWriter.withoutSecrets(text)
        for (pattern, replacement) in rules {
            clean = clean.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
        }
        clean = withoutLongQuotes(withoutWords(of: own, in: clean))
        guard clean.count > limit else { return clean }
        // A service says what is wrong first, and a traceback says it last.
        return clean.prefix(limit / 4) + "\n…\n" + clean.suffix(limit * 3 / 4)
    }

    private static func words(in text: String) -> [(word: String, range: Range<String.Index>)] {
        var words: [(String, Range<String.Index>)] = []
        text.enumerateSubstrings(in: text.startIndex..., options: .byWords) { word, range, _, _ in
            if let word { words.append((word.lowercased(), range)) }
        }
        return words
    }

    /// A name or short line goes wherever it stands. Of a longer text, any four words in a row go.
    private static func withoutWords(of own: [String], in text: String) -> String {
        var runs = [Int: Set<[String]>]()
        for entry in own {
            let words = words(in: entry).map(\.word)
            guard words.joined().count > 2 else { continue }
            let length = min(words.count, 4)
            for start in 0 ... words.count - length {
                runs[length, default: []].insert(Array(words[start ..< start + length]))
            }
        }
        let found = words(in: text)
        var taken = [Bool](repeating: false, count: found.count)
        for (length, wanted) in runs where found.count >= length {
            for start in 0 ... found.count - length
                where wanted.contains(found[start ..< start + length].map(\.word)) {
                for index in start ..< start + length {
                    taken[index] = true
                }
            }
        }
        var result = "", copied = text.startIndex, index = 0
        while index < found.count {
            guard taken[index] else { index += 1; continue }
            var last = index
            while last + 1 < found.count, taken[last + 1] {
                last += 1
            }
            result += text[copied ..< found[index].range.lowerBound] + removed
            copied = found[last].range.upperBound
            index = last + 1
        }
        return result + text[copied...]
    }

    /// Eight words or more in quotes are somebody's text, unless they are what a service calls its message.
    private static func withoutLongQuotes(_ text: String) -> String {
        let quoted = #"(?<![\w])(?:"(?:[^"\\\n]|\\.)*"|'(?:[^'\\\n]|\\.|'(?=\w))*'|“[^”\n]*”)"#
        guard let expression = try? NSRegularExpression(pattern: quoted) else { return text }
        var result = text
        for match in expression.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result),
                  result[range].split(whereSeparator: \.isWhitespace).count >= 8,
                  result[..<range.lowerBound].range(
                      of: #"(?i)(message|error|detail|msg|reason)["']?\s*[:=]\s*$"#, options: .regularExpression
                  ) == nil else { continue }
            result.replaceSubrange(range, with: "\"\(removed)\"")
        }
        return result
    }
}
