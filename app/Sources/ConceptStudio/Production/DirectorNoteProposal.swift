import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension DirectorNote {
    /// The ways Studio can act on a remark about a take. Each already exists without a note.
    enum Route: String, Decodable, CaseIterable {
        case trim, pause, crop
        case region, span, reframe, dialogue, performance
        case newTake
        /// No route does what was asked.
        case none
        /// The words ask for no change.
        case nothing

        /// The paid repair of the take this opens.
        var repair: TakeRepair.Operation? {
            switch self {
            case .region: .region
            case .span: .span
            case .reframe: .reframe
            case .dialogue: .dialogue
            case .performance: .performance
            default: nil
            }
        }
    }

    /// One action and the parts of the note it answers.
    struct Answer: Decodable, Identifiable {
        let words: [String]
        let route: Route
        let change: String
        var box: [Int] = []
        var firstFrame: Int?
        var lastFrame: Int?
        var matchesEarlierScene = false
        /// It belongs to this specific proposal, even if a revised note asks for the same thing.
        let id = UUID()

        private enum CodingKeys: CodingKey {
            case words, route, change, box, firstFrame, lastFrame, matchesEarlierScene
        }

        static let pause = Self(words: [], route: .pause, change: "Give the answer half a second.")

        private var area: CGRect? {
            guard box.count == 4, box.allSatisfy({ (0 ... 1000).contains($0) }), box[0] < box[2],
                  box[1] < box[3] else { return nil }
            return CGRect(x: box[0], y: box[1], width: box[2] - box[0], height: box[3] - box[1])
        }

        func region(in media: TakeMedia) -> RepairRegion? {
            guard route.repair?.needsBox == true, let area, media.width > 0, media.height > 0 else { return nil }
            // Normalize each axis separately, then use the same source-pixel rounding as drawing a mask.
            let size = CGSize(width: media.width, height: media.height)
            func point(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
                CGPoint(x: x * size.width / 1000, y: y * size.height / 1000)
            }
            return .selection(
                from: point(area.minX, area.minY), to: point(area.maxX, area.maxY),
                in: size, width: media.width, height: media.height
            )
        }

        /// What it does to the cut. Nil for a repair, a new take and no action at all.
        var cutChange: DirectorCutChange.Kind? {
            switch route {
            case .pause: return .pause
            case .trim:
                guard let firstFrame, let lastFrame, firstFrame <= lastFrame else { return nil }
                return .trim(firstFrame ... lastFrame)
            case .crop:
                guard let area else { return nil }
                let crop = SceneCrop(
                    x: area.minX / 1000, y: area.minY / 1000, width: area.width / 1000, height: area.height / 1000
                )
                return crop.isValid && !crop.isIdentity ? .crop(crop) : nil
            default: return nil
            }
        }
    }

    struct Proposal: Decodable {
        var answers: [Answer] = []
        /// What the director asked to leave alone.
        var keep: Set<RevisionScope.Part> = []

        private enum CodingKeys: CodingKey { case answers, keep }

        /// Sentences of the note that no answer quotes, so nobody thinks they were dealt with.
        func unanswered(in note: String) -> [String] {
            let quotes = answers.flatMap(\.words).map(NoteQuotes.plain)
            return note.components(separatedBy: .newlines).flatMap { line in
                line.split(after: /[.!?;]+\s+/)
            }.filter { sentence in
                let plain = NoteQuotes.plain(sentence)
                return plain.contains(where: \.isLetter)
                    && !quotes.contains { !$0.isEmpty && (plain.contains($0) || $0.contains(plain)) }
            }
        }
    }

    /// What decides whether an answer can be used for this take.
    struct Form {
        let note: String
        let routes: [Route]
        let frameCount: Int
        /// The source frames the shot plays now.
        let plays: Range<Int>
        let crop: SceneCrop?
        let model: ShotRenderModel
        /// Reference labels the shot's own text and cast have.
        let labels: Set<String>

        var answer: AnswerForm<Proposal> {
            AnswerForm(name: "DirectorNote", schema: schema, problems: problems)
        }

        func problems(_ reply: Proposal) -> [String] {
            guard !reply.answers.isEmpty else { return ["Answer every part of the note."] }
            var found = NoteQuotes.problems(reply.answers.map(\.words), in: note)
            let used = reply.answers.map(\.route)
            for route in [Route.trim, .pause, .crop, .newTake] where used.count(where: { $0 == route }) > 1 {
                found.append("Use \(route.rawValue) once. Put every quote it answers in its words.")
            }
            if used.contains(.newTake), used.contains(where: { $0.repair != nil }) {
                found.append("A new take replaces the one a repair would fix. Choose one or the other.")
            }
            return found + reply.answers.flatMap(problems)
        }

        private func problems(_ answer: Answer) -> [String] {
            let route = answer.route
            guard routes.contains(route) else { return ["This take can’t have \(route.rawValue)."] }
            guard route == .nothing || !answer.change.isBlank else { return ["Write the change for \(route.rawValue)."] }
            switch route {
            case .trim:
                guard case let .trim(frames) = answer.cutChange, frames.lowerBound >= 0,
                      frames.upperBound < frameCount else {
                    return ["Trim to an ordered pair of source frames from 0 to \(frameCount - 1)."]
                }
                return Range(frames) == plays ? ["The shot already plays those frames."] : []
            case .crop:
                guard case let .crop(kept) = answer.cutChange else {
                    return ["Give the part of the picture to keep as [left, top, right, bottom] from 0 to 1000."]
                }
                return kept == crop ? ["The shot already has that framing."] : []
            case .newTake:
                return model == .ltx25 ? ShotPromptCompiler.ltxProblems(in: answer.change)
                    : ShotPromptCompiler.foreignLabelProblems(in: answer.change, known: labels)
            default: return []
            }
        }

        private var schema: JSONValue {
            let string: JSONValue = .object(["type": .string("string")])
            let integer: JSONValue = .object(["type": .string("integer")])
            func list(_ items: JSONValue) -> JSONValue {
                .object(["type": .string("array"), "items": items])
            }
            func choice(_ names: [String]) -> JSONValue {
                .object(["type": .string("string"), "enum": .array(names.map(JSONValue.string))])
            }
            return .strictObject([
                ("answers", list(.strictObject([
                    ("words", list(string)),
                    ("route", choice(routes.map(\.rawValue))),
                    ("change", string),
                    ("box", list(integer)),
                    ("firstFrame", .nullable(integer)),
                    ("lastFrame", .nullable(integer)),
                    ("matchesEarlierScene", .object(["type": .string("boolean")])),
                ]))),
                ("keep", list(choice(RevisionScope.Part.allCases.map(\.rawValue)))),
            ])
        }
    }
}

/// Checks that a model quoted a note and gave each part of it one answer.
enum NoteQuotes {
    /// Spaces, letter case, curly quotes and the punctuation around a quote don't matter.
    static func plain(_ text: String) -> String {
        text.replacing("’", with: "'").replacing("“", with: "\"").replacing("”", with: "\"").lowercased()
            .split(whereSeparator: \.isWhitespace).joined(separator: " ")
            .trimmingCharacters(in: .whitespaces.union(.punctuationCharacters))
    }

    static func problems(_ quotes: [[String]], in note: String) -> [String] {
        let note = plain(note)
        var taken: [Range<String.Index>] = [], found: [String] = []
        if quotes.contains(where: \.isEmpty) { found.append("Quote the words of the note each answer is for.") }
        // The longest first, so a short quote can't take the only place a longer one fits.
        for quote in quotes.joined().sorted(by: { $0.count > $1.count }) {
            let words = plain(quote)
            let places = words.isEmpty ? [] : note.ranges(of: words)
            if places.isEmpty {
                found.append("“\(quote)” is not in the note. Copy the words exactly.")
            } else if let free = places.first(where: { place in !taken.contains { $0.overlaps(place) } }) {
                taken.append(free)
            } else {
                found.append("“\(quote)” is answered twice. Give each part of the note one answer.")
            }
        }
        return found
    }
}

private extension String {
    /// The pieces that end with a match of `separator`.
    func split(after separator: some RegexComponent) -> [String] {
        var pieces: [String] = [], start = startIndex
        for match in matches(of: separator) {
            pieces.append(String(self[start ..< match.range.upperBound]))
            start = match.range.upperBound
        }
        return (pieces + [String(self[start...])]).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
    }
}
