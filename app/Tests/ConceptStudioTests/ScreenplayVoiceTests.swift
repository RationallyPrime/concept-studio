import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// From a line in the script to the performance approved for whoever says it.
@MainActor struct ScreenplayVoiceTests {
    static func approve(
        _ lines: [String], for character: UUID, in project: inout ProductionProject
    ) throws -> VoiceAuditionRecord {
        let wav = VoiceCastingTests.makeWAV(amplitude: 0.2, seconds: 0.6)
        let voice = VoiceCatalog.builtIn[0]
        let saved = try project.saveVoiceAudition(VoiceAuditionResult(
            audioData: wav, sha256: VoiceCastingTests.sha256(wav),
            request: VoiceAuditionRequest(
                provider: voice.provider, voiceID: voice.voiceID, lines: lines, direction: ""
            ),
            provenance: VoiceAuditionProvenance(requestedModel: "test", returnedModel: "test", apiVersion: "test"),
            recordedAt: Date(timeIntervalSince1970: 0), audioFormat: VoiceWAV.inspect(wav)
        ), for: character)
        try project.setApprovedVoicePerformance(saved.id, for: character)
        return saved
    }

    @Test func aNameLeadsToTheVoiceTheDirectorNamedAndSaysWhichLineItIs() async throws {
        var film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        // A character with the speaker's own name. That alone must not connect them.
        let twin = film.project.newAsset(name: "BRYNJA", role: .character)
        let keeper = film.project.newAsset(name: "The keeper’s daughter", role: .character)
        try film.project.storeAsset(twin)
        try film.project.storeAsset(keeper)
        let recording = try Self.approve(["Oh.", "That was not you!"], for: keeper.id, in: &film.project)
        let script = try film.script.script
        let said = script.search("not* you")[0]
        #expect(try film.project.voice(of: "BRYNJA", saying: script.lines(in: said ... said), in: film.script) == nil)

        let original = try film.script
        var updated = original
        updated.cast("BRYNJA", as: keeper.id)
        try film.project.saveScreenplay(updated, replacing: original)
        // A name that is spoken from off screen, or goes on speaking, is the same person.
        let spoken = try await film.passages("--all").filter { $0["speaker"] as? String == "BRYNJA" }
        #expect(spoken.count == 7)
        let voices = spoken.compactMap { $0["voice"] as? [String: Any] }
        #expect(voices.allSatisfy { $0["approvedPerformanceID"] as? String == recording.id.uuidString })
        let match = spoken.filter { ($0["voice"] as? [String: Any])?["saysThisLine"] as? Bool == true }
        #expect(match.map { $0["text"] as? String } == ["BRYNJA (CONT'D)", "That was *not* you."])
        #expect(try await film.passages("--find", "let the light go out").first?["voice"] == nil)

        // A rewrite changes no names, and a character who has left is nobody's voice.
        try film.rewrite { $0.replacing("Rain on the window.", with: "Hail on the window.") }
        #expect(try film.script.record.speakers == ["BRYNJA": keeper.id])
        var gone = try film.script
        gone.cast("BRYNJA", as: UUID())
        #expect(film.project.voice(of: "BRYNJA", saying: ["Anything"], in: gone) == nil)
    }

    @Test func voiceCastingOpensOnceOnTheRightCharacter() async throws {
        var film = try await ScreenplayLinkTests.Film()
        defer { film.remove() }
        let keeper = film.project.newAsset(name: "Keeper", role: .character)
        try film.project.storeAsset(keeper)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.production = film.project
        session.openVoiceCasting(of: keeper.id)
        #expect(session.workspace == .castWorld(film.project.id))
        #expect(session.castSelection == keeper.id)
        #expect(session.screenplay.takeVoices())
        #expect(!session.screenplay.takeVoices())
    }
}
