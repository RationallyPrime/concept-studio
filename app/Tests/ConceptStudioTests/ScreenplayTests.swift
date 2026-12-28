@testable import ConceptStudio
import Foundation
import Testing

/// Reading a script: what each line is, and that no line is taken for another.
struct ScreenplayTests {
    static let fixture = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "Fixtures/Screenplay/Which Knock.fountain")

    private func read(_ text: String) throws -> Screenplay {
        try Screenplay(data: Data(text.utf8))
    }

    private func shape(_ text: String) throws -> [String] {
        try read(text).passages.map { "\($0.kind.rawValue): \($0.text)" }
    }

    @Test func aScriptKeepsItsWordsTheirKindAndWhoSaysThem() throws {
        let script = try Screenplay(data: Data(contentsOf: Self.fixture))
        #expect(script.title.first?.lines == ["Which Knock Was That?"])
        let kinds = Dictionary(grouping: script.passages, by: \.kind).mapValues { $0.map(\.text) }
        #expect(kinds[.heading]?.count == 3)
        #expect(kinds[.sound] == ["KNOCK.", "KNOCK.", "KNOCK."])
        #expect(kinds[.action]?.contains("BLACK.") == true)
        #expect(kinds[.transition] == ["FADE OUT."])
        #expect(kinds[.parenthetical] == ["(to the kettle)"])
        #expect(script.passages.filter { $0.kind == .dialogue }.compactMap(\.speaker)
            == ["BRYNJA", "BRYNJA", "OLD TOM", "BRYNJA"])
        // Line numbers are the file's own.
        let lines = try String(contentsOf: Self.fixture, encoding: .utf8).components(separatedBy: "\n")
        for passage in script.passages {
            #expect(lines[passage.line - 1].contains(passage.text.prefix(12)))
        }
    }

    @Test func aSpeechIsFoundFromAnyOfItsLines() {
        let script = Screenplay(
            text: "INT. STAIRS - NIGHT\n\nDust.\n\nBRYNJA\n(low)\nOne.\n\nBRYNJA\nTwo.\n\nDark.", revision: "test"
        )
        #expect((0 ..< script.passages.count).map(script.cue) == [0, 1, 2, 2, 2, 5, 5, 7])
        #expect(script.speech(at: script.cue(of: 4)) == 2 ... 4)
    }

    @Test func theSameSoundInThreePlacesIsThreePassages() throws {
        let script = try Screenplay(data: Data(contentsOf: Self.fixture))
        let knocks = script.search("knock")
        #expect(knocks.count == 3)
        #expect(Set(knocks.map { script.passages[$0].id }).count == 3)
        #expect(knocks.map { script.heading(of: $0)?.line } == [5, 17, 33])
        #expect(script.search("KNOCK.") == knocks)
        // Part of a word counts only when the whole word is nowhere.
        #expect(script.search("pocket").map { script.passages[$0].text } == [
            "She sets out two cups and pockets the key.",
        ])
        #expect(script.search("you've let").count == 1)
        #expect(script.search("  ").isEmpty)
    }

    @Test func fountainsOwnMarksAreReadAndNotShown() throws {
        #expect(try shape("""
        # Act one
        = She hears it.

        .THE SEA, 1911

        !BOOM.

        @McAvoy
        Aye.

        STEEL ^
        And me.

        > THE END <

        > Slow wipe:

        [[Ask about the door.]]

        ~La la

        ===

        INT./EXT. CAR - DAY #12A#
        """) == [
            "section: Act one", "synopsis: She hears it.", "heading: THE SEA, 1911", "action: BOOM.",
            "character: McAvoy", "dialogue: Aye.", "character: STEEL", "dialogue: And me.", "centered: THE END",
            "transition: Slow wipe:", "note: Ask about the door.", "lyric: La la", "heading: INT./EXT. CAR - DAY",
        ])
    }

    @Test func linesThatOnlyLookLikeSomethingElseAreLeftAlone() throws {
        #expect(try shape("FADE IN:\n\nInternal bleeding.\n\n...and then nothing.\n\nHe waits.\nHe waits more.") == [
            "transition: FADE IN:", "action: Internal bleeding.", "action: ...and then nothing.",
            "action: He waits.\nHe waits more.",
        ])
        // Calling somebody by name is not a noise.
        #expect(try shape("ANNA\nWhat?\n\nANNA!\n\nCRASH CRASH.\n\nDOOR SLAMS.") == [
            "character: ANNA", "dialogue: What?", "action: ANNA!", "sound: CRASH CRASH.", "action: DOOR SLAMS.",
        ])
    }

    @Test func aNoteRunsToItsEndAndAnOpenOneHidesNothing() throws {
        #expect(try shape("[[Maybe:\n\nEXT. ROOF - NIGHT\n\nShe jumps.]]\n\nEXT. SEA - DAY") == [
            "note: Maybe:\n\nEXT. ROOF - NIGHT\n\nShe jumps.", "heading: EXT. SEA - DAY",
        ])
        #expect(try shape("[[Never closed\n\nEXT. SEA - DAY\n\n[[Fine.]]") == [
            "note: Never closed", "heading: EXT. SEA - DAY", "note: Fine.",
        ])
    }

    @Test func cutTextLeavesNoWordsAndMovesNoLineNumbers() throws {
        let script = try read("One.\r\n\r\n/* Gone.\r\n\r\nAlso gone. */\r\n\r\nTwo.")
        #expect(script.passages.map(\.text) == ["One.", "Two."])
        #expect(script.passages.map(\.line) == [1, 7])
        #expect(throws: (any Error).self) { try Screenplay(data: Data([0x48, 0xE9, 0x20, 0xC3, 0x28])) }
    }

    @Test func emphasisIsDrawnAndSinglesAreKept() {
        #expect(String(ScreenplayText.styled("That was *not* you.").characters) == "That was not you.")
        #expect(String(ScreenplayText.styled("***All*** **three** _kinds_").characters) == "All three kinds")
        #expect(String(ScreenplayText.styled("2 * 3 and a_b").characters) == "2 * 3 and a_b")
    }
}
