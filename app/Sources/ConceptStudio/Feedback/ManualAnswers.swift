import ConceptCore
import Foundation

/// A part of the manual that ships in the app: one heading and what is under it.
struct ManualSection: Equatable, Sendable {
    let title: String
    /// The heading's place in the Help pages, named the way the pages are built.
    let anchor: String
    /// The chapter it belongs to.
    let chapter: String
    /// Empty for a chapter that is only its sections.
    var text: String

    static let bundled: [ManualSection] = {
        guard let url = Bundle.module.url(forResource: "Manual", withExtension: "md"),
              let manual = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        return parse(manual)
    }()

    static func parse(_ manual: String) -> [ManualSection] {
        var sections: [ManualSection] = []
        var seen: [String: Int] = [:]
        var chapter = "", inCode = false
        for line in manual.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.hasPrefix("```") { inCode.toggle() }
            let marks = line.prefix { $0 == "#" }.count
            guard !inCode, marks == 2 || marks == 3, line.dropFirst(marks).hasPrefix(" ") else {
                if !sections.isEmpty { sections[sections.count - 1].text += "\n" + line }
                continue
            }
            let title = line.dropFirst(marks).trimmingCharacters(in: .whitespaces)
            if marks == 2 { chapter = title }
            let plain = anchor(for: title)
            let repeats = seen[plain, default: 0]
            seen[plain] = repeats + 1
            sections.append(ManualSection(
                title: title, anchor: repeats == 0 ? plain : "\(plain)-\(repeats)", chapter: chapter, text: ""
            ))
        }
        return sections.filter { $0.title != "Contents" }
    }

    /// The rule Pandoc names headings by.
    private static func anchor(for title: String) -> String {
        let kept = title.lowercased().filter { $0.isLetter || $0.isNumber || "_-. ".contains($0) }
        return String(kept.split(separator: " ").joined(separator: "-").drop { !$0.isLetter })
    }

    /// The part about the person's screen (a whole chapter when the screen is about one), then the parts that share
    /// words with the question, rarer words counting for more.
    static func relevant(to question: String, screen: String, in sections: [ManualSection]) -> [ManualSection] {
        let words = Set(question.lowercased().split { !$0.isLetter && !$0.isNumber }.map { word in
            String(word.count > 3 && word.hasSuffix("s") ? word.dropLast() : word)
        }.filter { $0.count > 2 })
        let texts = sections.map { ($0.title.lowercased(), $0.text.lowercased()) }
        var scores = [Double](repeating: 0, count: sections.count)
        for word in words {
            let found = texts.indices.filter { texts[$0].0.contains(word) || texts[$0].1.contains(word) }
            let weight = log(Double(sections.count) / Double(max(found.count, 1)))
            for index in found {
                scores[index] += weight * (texts[index].0.contains(word) ? 3 : 1)
            }
        }
        let screenSection = sections.first { $0.anchor == screen }
        func isHere(_ section: ManualSection) -> Bool {
            section.anchor == screen
                || (screenSection?.title == screenSection?.chapter && section.chapter == screenSection?.title)
        }
        let here = sections.filter(isHere)
        let others = sections.indices.filter { scores[$0] > 0 && !isHere(sections[$0]) }
            .sorted { scores[$0] == scores[$1] ? $0 < $1 : scores[$0] > scores[$1] }
        return (here + others.map { sections[$0] }).filter { !$0.text.isBlank }
    }
}

/// An answer to “how do I…”, with the part of the manual it came from.
struct ManualAnswer: Equatable {
    let text: String
    let section: ManualSection?
}

@MainActor
extension StudioSession {
    /// Answers from the manual alone. `screen` is the anchor of the part about the screen the person is on.
    func answerHelp(
        _ question: String, screen: String, transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> ManualAnswer {
        struct Reply: Decodable {
            let answer: String
            let chapter: String
        }
        let sections = ManualSection.relevant(to: question, screen: screen, in: ManualSection.bundled)
        let facts = try await gatherFacts(for: .answerHelp) { _ in
            sections.map { section in
                ModelFact(
                    .manual, name: section.title, source: "User manual, \(section.chapter)", text: section.text
                )
            }
        }
        let titles = Set(facts.sent.map(\.name))
        let here = ManualSection.bundled.first { $0.anchor == screen }
        let place = here.map { "The part about the screen they are on is “\($0.title)”.\n\n" } ?? ""
        let text: JSONValue = .object(["type": .string("string")])
        let form = AnswerForm<Reply>(
            name: "ManualAnswer", schema: .strictObject([("answer", text), ("chapter", text)])
        ) { reply in
            var problems: [String] = []
            if reply.answer.isBlank { problems.append("Put the answer in answer. It was empty.") }
            if !reply.chapter.isEmpty, !titles.contains(reply.chapter) {
                problems.append("“\(reply.chapter)” is not the title of a part you were given. Copy one, or leave "
                    + "chapter empty.")
            }
            return problems
        }
        let reply = try await ask(
            .answerHelp, about: [.text(place + "Question: " + question)], knowing: facts, for: form,
            transport: transport
        ).output
        return ManualAnswer(text: reply.answer, section: sections.first { $0.title == reply.chapter })
    }
}
