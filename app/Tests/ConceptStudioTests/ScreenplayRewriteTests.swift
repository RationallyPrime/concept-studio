@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

/// What a rewrite does to the passages of a script, and to the links of a film.
@MainActor struct ScreenplayRewriteTests {
    private func script(_ text: String) -> Screenplay {
        Screenplay(text: text, revision: String(text.hashValue))
    }

    private func original() throws -> Screenplay {
        try Screenplay(data: Data(contentsOf: ScreenplayTests.fixture))
    }

    /// The lines three knocks, or any other words, are on after a rewrite. Nil where Studio has to ask.
    private func places(
        of words: String, in old: Screenplay, after change: (String) -> String
    ) throws -> [Int?] {
        let new = script(change(old.text))
        #expect(new.text != old.text)
        let rewrite = ScreenplayRewrite(from: old, to: new)
        return old.search(words).map { rewrite.places[$0].map { new.passages[$0].line } }
    }

    @Test func aLineAddedAboveMovesEveryPassageAndLosesNone() throws {
        let old = try original()
        let new = script(old.text.replacing("Rain on the window.", with: "Thunder, far out.\n\nRain on the window."))
        let rewrite = ScreenplayRewrite(from: old, to: new)
        #expect(old.passages.indices.allSatisfy { index in
            rewrite.places[index].map { new.passages[$0].text == old.passages[index].text } == true
        })
    }

    @Test func removingOneKnockNeverHandsItsLinkToAnother() throws {
        let old = try original()
        let middle = "BLACK.\n\nKNOCK.\n\n"
        #expect(try places(of: "KNOCK", in: old) { $0.replacing(middle, with: "BLACK.\n\n") } == [9, nil, 37])
        // Gone, although the same word is still on two other lines: those have their own passages.
        let new = script(old.text.replacing(middle, with: "BLACK.\n\n"))
        let rewrite = ScreenplayRewrite(from: old, to: new)
        #expect(rewrite.doubt(about: old.search("KNOCK")[1]) == .gone)
    }

    @Test func aSecondKnockBesideTheFirstIsAQuestion() throws {
        let old = try original()
        let change = { (text: String) in text.replacing("BRYNJA looks up", with: "KNOCK.\n\nBRYNJA looks up") }
        #expect(try places(of: "KNOCK", in: old, after: change) == [nil, 25, 41])
        let new = script(change(old.text))
        let doubt = ScreenplayRewrite(from: old, to: new).doubt(about: old.search("KNOCK")[0])
        #expect(doubt.candidates.map { new.passages[$0].line } == [9, 11])
    }

    @Test func aChangedLineSaysWhatReplacedIt() throws {
        let old = try original()
        let new = script(old.text.replacing("That was you.", with: "Hush, you old thing."))
        let rewrite = ScreenplayRewrite(from: old, to: new)
        let line = old.search("That was you")[0]
        #expect(rewrite.places[line] == nil)
        #expect(rewrite.doubt(about: line).candidates.map { new.passages[$0].text } == ["Hush, you old thing."])
        #expect(old.passages.indices.allSatisfy { $0 == line || rewrite.places[$0] == $0 })
    }

    @Test func theSameWordsFromAnotherMouthAreNotTheSameLine() throws {
        let old = try original()
        let change = { (text: String) in text.replacing("OLD TOM (O.S.)", with: "BRYNJA") }
        #expect(try places(of: "let the light go out", in: old, after: change) == [nil])
    }

    @Test func curledQuotesChangeNeitherAWordNorAName() {
        let old = script("INT. STAIRS - NIGHT\n\nO'NEIL\nIt's shut.\n\nO'NEIL (CONT'D)\nWe must leave this room.")
        let new = script(old.text.replacing("'", with: "’"))
        #expect(ScreenplayRewrite(from: old, to: new).places.count == old.passages.count)
    }

    /// A scene is added, a heading is repeated and two scenes trade places.
    @Test func scenesThatMoveTakeTheirPassagesWithThem() throws {
        let old = try original()
        let scenes = old.text.components(separatedBy: "INT. ")
        let added = "LIGHTHOUSE KITCHEN - NIGHT\n\nA gull walks across the empty table.\n\nKNOCK.\n\nBRYNJA\nShoo.\n\n"
        let new = script([scenes[0], scenes[2], added, scenes[1], scenes[3]].joined(separator: "INT. "))
        let rewrite = ScreenplayRewrite(from: old, to: new)
        for (from, to) in rewrite.places {
            #expect(new.passages[to].text == old.passages[from].text)
            #expect(new.passages[to].heading.map { new.passages[$0 + 1].text }
                == old.passages[from].heading.map { old.passages[$0 + 1].text })
        }
        let headings = old.passages.indices.filter { old.passages[$0].kind == .heading }
        #expect(headings.allSatisfy { rewrite.places[$0] != nil })
        #expect(old.search("KNOCK").compactMap { rewrite.places[$0] }.count >= 2)
    }

    @Test func aFileWithoutTheScriptsKeepsItsLinksUntilARewrite() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        try film.link(3, to: [film.shot])
        let url = film.folder.appendingPathComponent("screenplay.json")
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        for key in saved.keys where !["version", "source", "links"].contains(key) {
            saved[key] = nil
        }
        try JSONSerialization.data(withJSONObject: saved).write(to: url)
        #expect(try film.script.targets(at: 3) == [film.shot])
        try film.rewrite { "Title: Another\n\n" + $0 }
        #expect(try film.script.needingReview.count == 1)
    }

    @Test func aRewriteKeepsTheLinksItCanAndTheDirectorSettlesTheRest() async throws {
        let film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let old = try film.script.script
        let knocks = old.search("KNOCK")
        let line = old.search("That was you")[0]
        for index in [knocks[0], knocks[2], line] {
            try film.link(index, to: [film.shot])
        }
        let edit = try film.project.edit(for: film.take.sceneID)
        try film.rewrite {
            $0.replacing("Rain on the window.", with: "Hail on the window.")
                .replacing("BRYNJA looks up", with: "KNOCK.\n\nBRYNJA looks up")
                .replacing("That was you.", with: "Hush.")
        }
        let answer = try await film.ask()
        #expect(answer["linksKeptThroughRewrite"] as? Int == 1)
        let review = try #require(answer["linksToReview"] as? [[String: Any]])
        #expect(review.map { $0["reason"] as? String } == ["unclear", "changed"])
        #expect((review[1]["candidates"] as? [[String: Any]])?.first?["text"] as? String == "Hush.")
        let found = try await film.passages("--find", "KNOCK")
        #expect(found.map { $0["coverage"] as? String } == [nil, nil, nil, "in_cut"])

        let original = try film.script
        var updated = original
        let first = updated.needingReview[0]
        updated.confirm(first.id, at: updated.script.search("KNOCK")[1])
        updated.removeLink(updated.needingReview[0].id)
        try film.project.saveScreenplay(updated, replacing: original)
        let settled = try film.script
        #expect(settled.needingReview.isEmpty)
        #expect(settled.script.search("KNOCK").map { settled.targets(at: $0) } == [[], [film.shot], [], [film.shot]])
        // One link still belongs to the first script, so its words stay. Nothing points at them without it.
        #expect(settled.record.scripts.count == 2)
        updated.link(updated.script.search("KNOCK")[3], to: [])
        #expect(updated.record.scripts.count == 1)
        #expect(try film.project.edit(for: film.take.sceneID) == edit)
    }
}
