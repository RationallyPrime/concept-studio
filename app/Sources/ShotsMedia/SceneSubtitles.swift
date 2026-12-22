import CoreMedia
import Foundation

/// The spoken lines of a cut, timed to what the cut plays. Trims, repeats and splits move or drop a line with
/// its picture.
public struct SceneSubtitles: Equatable, Sendable {
    /// One line as its take speaks it, in seconds from the take's first frame.
    public struct Line: Equatable, Sendable {
        public let text: String
        public let start: Double
        public let duration: Double

        /// `spoken` is the length of a recording of this line. Without one the length is a reading-speed estimate.
        public init(_ text: String, start: Double, spoken: Double? = nil) {
            self.text = text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
            self.start = start
            duration = spoken ?? max(Self.shortest, Double(self.text.count) / Self.charactersPerSecond)
        }

        fileprivate init(part text: String, start: Double, duration: Double) {
            self.text = text
            self.start = start
            self.duration = duration
        }

        private static let charactersPerSecond = 15.0
        private static let shortest = 1.2
    }

    public struct Cue: Equatable, Sendable {
        public let start: Double
        public let end: Double
        /// Rows joined by line breaks.
        public let text: String
    }

    public let cues: [Cue]

    /// `lines` holds the lines of the take each placement plays, by placement ID.
    public init(_ cut: SceneCut, lines: [UUID: [Line]]) {
        var played: [Played] = []
        for placement in cut.placements {
            // Finished media starts at zero, so the original take's clock says where this placement comes in.
            guard placement.url != nil,
                  let first = placement.frameTimes.first, let last = placement.frameTimes.last,
                  placement.frameTimes.indices.contains(placement.inFrame) else { continue }
            let entrance = (placement.frameTimes[placement.inFrame] - first).seconds
            let exit = entrance + placement.duration.seconds
            let length = (last - first).seconds
            for line in (lines[placement.id] ?? []).flatMap({ $0.ending(by: length).screens }) {
                let from = max(line.start, entrance), to = min(line.start + line.duration, exit)
                guard from < to else { continue }
                let shift = placement.offset.seconds - entrance
                let part = Played(line: line, source: from ... to, start: from + shift, end: to + shift)
                // A split leaves one line in two placements that still meet.
                if let index = played.lastIndex(where: { $0.continues(into: part) }) {
                    played[index].source = played[index].source.lowerBound ... to
                    played[index].end = part.end
                } else {
                    played.append(part)
                }
            }
        }
        // When most of a line was trimmed away, its words would claim something nobody hears.
        cues = Self.withoutOverlaps(
            played.filter { $0.end - $0.start >= $0.line.duration / 2 }.sorted { $0.start < $1.start }
        )
    }

    /// SubRip, the format players, YouTube, Final Cut and Resolve all read.
    public var srt: String {
        cues.enumerated().map { index, cue in
            "\(index + 1)\n\(Self.stamp(cue.start)) --> \(Self.stamp(cue.end))\n\(cue.text)\n"
        }.joined(separator: "\n")
    }

    /// Where players look for the subtitles of a movie.
    public static func url(beside movie: URL) -> URL {
        movie.deletingPathExtension().appendingPathExtension("srt")
    }

    func write(beside movie: URL) throws {
        guard !cues.isEmpty else { return }
        try Data(srt.utf8).write(to: Self.url(beside: movie))
    }

    private struct Played {
        let line: Line
        var source: ClosedRange<Double>
        let start: Double
        var end: Double

        func continues(into next: Played) -> Bool {
            let tolerance = 0.001
            return line == next.line && abs(end - next.start) < tolerance
                && abs(source.upperBound - next.source.lowerBound) < tolerance
        }
    }

    /// A line gives way when the next one starts. Lines that start together share one cue, a dash before each.
    private static func withoutOverlaps(_ played: [Played]) -> [Cue] {
        var groups: [(start: Double, end: Double, texts: [String])] = []
        for part in played {
            guard let last = groups.last, part.start < last.end else {
                groups.append((part.start, part.end, [part.line.text]))
                continue
            }
            if part.start - last.start >= 0.5 {
                groups[groups.count - 1].end = part.start
                groups.append((part.start, part.end, [part.line.text]))
            } else {
                groups[groups.count - 1].end = max(last.end, part.end)
                groups[groups.count - 1].texts.append(part.line.text)
            }
        }
        return groups.map { group in
            let rows = group.texts.count == 1
                ? group.texts : group.texts.map { "- " + $0.replacingOccurrences(of: "\n", with: " ") }
            return Cue(start: group.start, end: group.end, text: rows.joined(separator: "\n"))
        }
    }

    private static func stamp(_ seconds: Double) -> String {
        let total = Int((seconds * 1000).rounded())
        return String(
            format: "%02d:%02d:%02d,%03d", total / 3_600_000, total / 60000 % 60, total / 1000 % 60, total % 1000
        )
    }
}

private extension SceneSubtitles.Line {
    static let rowLength = 42

    /// An estimated length can run on past the last frame, where nothing is heard.
    func ending(by end: Double) -> Self {
        Self(part: text, start: start, duration: max(0, min(duration, end - start)))
    }

    /// A long speech is shown as several screens of two rows, each for its share of the words.
    var screens: [Self] {
        let rows = Self.rows(of: text.split(separator: " "))
        guard !rows.isEmpty else { return [] }
        let screens = stride(from: 0, to: rows.count, by: 2).map {
            rows[$0 ..< min($0 + 2, rows.count)].flatMap(\.self)
        }
        let total = Double(screens.reduce(0) { $0 + Self.length($1) })
        var cursor = start
        return screens.map { words in
            let share = duration * Double(Self.length(words)) / total
            defer { cursor += share }
            return Self(part: Self.balanced(words), start: cursor, duration: share)
        }
    }

    private static func rows(of words: [Substring]) -> [[Substring]] {
        words.reduce(into: []) { rows, word in
            if let row = rows.last, length(row + [word]) <= rowLength {
                rows[rows.count - 1].append(word)
            } else {
                rows.append([word])
            }
        }
    }

    /// Two rows of nearly the same length read better than a full one and a leftover word.
    private static func balanced(_ words: [Substring]) -> String {
        guard length(words) > rowLength, words.count > 1 else { return words.joined(separator: " ") }
        let split = (1 ..< words.count).min {
            max(length(words[..<$0]), length(words[$0...])) < max(length(words[..<$1]), length(words[$1...]))
        } ?? 1
        return words[..<split].joined(separator: " ") + "\n" + words[split...].joined(separator: " ")
    }

    private static func length(_ words: some Collection<Substring>) -> Int {
        words.reduce(max(0, words.count - 1)) { $0 + $1.count }
    }
}
