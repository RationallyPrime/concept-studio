import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// Help answers from the manual and explains failures the table doesn't know. Neither is about a film, and neither
/// carries the person's words or secrets further than they wrote them.
@Suite("answers from the manual and about failures")
@MainActor
struct HelpAnswerTests {
    @Test func everyScreensHelpFindsItsPartOfTheBundledManual() {
        let anchors = Set(ManualSection.bundled.map(\.anchor))
        #expect(ScreenHelp.allCases.map(\.anchor).filter { !anchors.contains($0) } == [])
    }

    @Test func anAnswerLinksToAPartThatWasSentAndNeverAsksAboutTheFilm() async throws {
        let film = try ProductionProject.create(at: temporaryTestDirectory("help"))
        defer { try? FileManager.default.removeItem(at: film.directory) }
        let screen = ScreenHelp.sceneEdit.anchor
        // This screen is a chapter, so its first part with words of its own stands for it.
        let here = try #require(
            ManualSection.relevant(to: "", screen: screen, in: ManualSection.bundled).first
        )
        // The first answer names a part that doesn't exist, so the model is asked once more.
        let invented = #"{"answer":"Press it.","chapter":"The secret chapter"}"#
        let honest = #"{"answer":"Press Split.","chapter":"\#(here.title)"}"#
        let lab = StandInLab { words in words.contains("is not the title") ? honest : invented }
        let session = StudioSession.withLab(film: film)
        session.chooseAccount(.anthropic, for: .answerHelp)
        session.filmSharing[film.id] = false

        let answer = try await session.answerHelp("How do I split a take?", screen: screen, transport: lab)

        #expect(answer.text == "Press Split.")
        #expect(answer.section == here)
        let sent = try #require(await lab.requests.first)
        #expect(sent.contains("Fact: \(here.title)"))
        #expect(sent.count < 45000)
    }

    @Test func aFailureCarriesNoKeysPathsAddressesOrTheDirectorsWords() {
        let shot = "Mara crosses the flooded platform holding the brass lantern above her head"
        let failure = """
        Traceback (most recent call last):
          File "/Users/someone/Movies/Night Train/cache/run.py", line 41, in render
        RuntimeError: Expected 16 channels but got 4
        {"prompt": "wide shot, the flooded platform holding the brass lantern", "seed": 4}
        Lantern Keeper could not be rendered: holding the brass lantern above her head
        GET https://abc123def456ghi-8188.proxy.runpod.net/view?token=hf_ABCDEFGHIJKLMNOP returned HTTP 500
        Authorization: Bearer sk-proj-abcdefgh12345678
        Could not open /workspace/inputs/mara take 2.png for writing
        """
        let sent = FailureRedaction.clean(failure, removing: [shot, "Lantern Keeper", "Night Train"])

        for secret in [
            "someone", "Night Train", "flooded platform", "brass lantern", "Lantern Keeper", "hf_ABC", "sk-proj",
            "abc123def456ghi", "token=", "mara", "workspace",
        ] {
            #expect(!sent.contains(secret), "\(secret) went along: \(sent)")
        }
        // What the error says is what the model is there to read.
        for kept in ["Expected 16 channels but got 4", "line 41", "HTTP 500", "could not be rendered"] {
            #expect(sent.contains(kept), "\(kept) was lost: \(sent)")
        }
    }

    @Test func aServicesOwnLongMessageStaysReadable() {
        let failure = #"HTTP 400: {"error":{"message":"The requested model does not support images in this region"}}"#
        #expect(FailureRedaction.clean(failure, removing: []) == failure)
    }

    @Test func anUnknownFailureCanLeadToASetting() async throws {
        let lab = StandInLab { _ in
            #"{"meaning":"The key was not accepted.","next":"Add it again.","setting":"modelAccounts"}"#
        }
        let session = StudioSession.withLab()
        session.chooseAccount(.anthropic, for: .explainFailure)

        let meaning = try await session.explainFailure("HTTP 418: teapot", transport: lab)

        #expect(meaning.fix == .settings(.modelAccounts))
        #expect(await lab.requests == ["HTTP 418: teapot"])
    }
}
