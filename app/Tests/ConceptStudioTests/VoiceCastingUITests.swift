import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Synchronization
import Testing

private struct StubCastingHTTP: HTTPTransport {
    let run: @Sendable (URLRequest) throws -> HTTPResponse
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        try run(request)
    }
}

private final class StubCastingSocket: VoiceRealtimeConnection, Sendable {
    private let messages: Mutex<[String]>

    init(messages: [String]) {
        self.messages = Mutex(messages)
    }

    func send(_: String) async throws {}

    func receive() async throws -> String {
        let next = messages.withLock { list -> String? in
            guard !list.isEmpty else { return nil }
            return list.removeFirst()
        }
        guard let next else { throw URLError(.networkConnectionLost) }
        return next
    }

    func close() async {}
}

private struct StubCastingRealtime: VoiceRealtimeTransport {
    let messages: [String]
    func connect(_: URLRequest) async throws -> any VoiceRealtimeConnection {
        StubCastingSocket(messages: messages)
    }
}

@MainActor @Suite("Voice casting UI and visibility")
struct VoiceCastingUITests {
    private func makeSeededProject(at root: URL) throws -> (ProductionProject, ProductionAsset, VoiceAuditionRecord) {
        var project = try ProductionProject.create(at: root, name: "Visibility Test")
        let role = project.newAsset(name: "Scout", role: .character)
        try project.storeAsset(role)
        let wav = VoiceCastingTests.makeWAV(amplitude: 0.25)
        let format = try VoiceWAV.inspect(wav)
        let saved = try project.saveVoiceAudition(
            VoiceAuditionResult(
                audioData: wav,
                sha256: VoiceCastingTests.sha256(wav),
                request: VoiceAuditionRequest(
                    provider: .gemini,
                    voiceID: "Zephyr",
                    lines: ["Coast is clear."],
                    direction: "Quiet."
                ),
                provenance: VoiceAuditionProvenance(
                    requestedModel: "gemini-3.8-flash-tts",
                    returnedModel: "gemini-3.8-flash-tts",
                    apiVersion: "v1beta",
                    endpoint: "interactions"
                ),
                recordedAt: Date(),
                audioFormat: format
            ),
            for: role.id
        )
        try project.setChosenVoice(VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date()), for: role.id)
        try project.setApprovedVoicePerformance(saved.id, for: role.id)
        return (project, role, saved)
    }

    private func makeSoundExcerptAsset(in project: inout ProductionProject, root: URL) throws -> ProductionAsset {
        let clipFile = root.appendingPathComponent("outside-clip.wav")
        try VoiceCastingTests.makeWAV(amplitude: 0.2).write(to: clipFile)
        let excerpt = TakeExcerpt(
            kind: .sound,
            sceneID: "scene-1",
            shotID: "shot-1",
            takeID: UUID(),
            movieSHA256: String(repeating: "a", count: 64),
            firstFrame: 0,
            lastFrame: 12,
            startSeconds: 0,
            endSeconds: 0.5,
            audioTrack: 0
        )
        return try project.saveExcerpt(clipFile, excerpt, name: "Room Tone", role: .audio)
    }

    private func makeStubTransports() -> (StubCastingHTTP, StubCastingRealtime) {
        let geminiWAV = VoiceCastingTests.makeWAV(amplitude: 0.22, seconds: 0.6)
        let httpStub = StubCastingHTTP { _ in
            let body: [String: Any] = [
                "id": "gem-e2e-1",
                "model": "gemini-3.8-flash-tts",
                "outputs": [["type": "audio", "data": geminiWAV.base64EncodedString()]],
            ]
            return try HTTPResponse(status: 200, body: JSONSerialization.data(withJSONObject: body))
        }
        let openAIPCM = Data(VoiceCastingTests.makeWAV(amplitude: 0.30, seconds: 0.6).dropFirst(44))
        let realtimeStub = StubCastingRealtime(messages: [
            #"{"type":"session.created","session":{"model":"gpt-realtime-2.1"}}"#,
            #"{"type":"response.output_audio.delta","delta":"\#(openAIPCM.base64EncodedString())"}"#,
            #"{"type":"response.done","response":{"id":"oa-e2e-1","status":"completed"}}"#,
        ])
        return (httpStub, realtimeStub)
    }

    @Test func hidingVoiceCastingRemovesAllEntryPointsWhilePreservingCastDataAndApprovals() async throws {
        let root = temporaryTestDirectory("voice-ui-visibility")
        let prefs = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); prefs.remove() }

        let (project, role, saved) = try makeSeededProject(at: root)
        let session = makeTestSession(preferences: prefs.defaults)
        session.production = project
        session.castSelection = role.id

        let enabledControls = ShotControls(content: CastWorldView(session: session))
        try await waitUntil { enabledControls.containsText("Voice casting…") }
        #expect(enabledControls.containsText("Open voice casting…"))
        enabledControls.close()

        session.voiceCastingAvailability = .advancedOnly
        session.advancedUser = false
        let advancedHidden = ShotControls(content: CastWorldView(session: session))
        try await waitUntil { advancedHidden.containsText("Scout") }
        #expect(!advancedHidden.containsText("Voice casting…"))
        #expect(!advancedHidden.containsText("Open voice casting…"))
        advancedHidden.close()

        session.advancedUser = true
        let advancedShown = ShotControls(content: CastWorldView(session: session))
        try await waitUntil { advancedShown.containsText("Voice casting…") }
        #expect(advancedShown.containsText("Open voice casting…"))
        advancedShown.close()

        session.voiceCastingAvailability = .disabled
        let disabledControls = ShotControls(content: CastWorldView(session: session))
        try await waitUntil { disabledControls.containsText("Scout") }
        #expect(!disabledControls.containsText("Voice casting…"))
        #expect(!disabledControls.containsText("Open voice casting…"))
        disabledControls.close()

        var edited = try #require(session.production)
        var renamed = try #require(edited.assets.first { $0.id == role.id })
        renamed.description = "Updated visual notes"
        try edited.storeAsset(renamed)

        let soundAsset = try makeSoundExcerptAsset(in: &edited, root: root)
        session.production = edited
        session.castSelection = soundAsset.id
        let clipControls = ShotControls(content: CastWorldView(session: session))
        try await waitUntil { clipControls.containsText("Sound from a take") }
        #expect(!clipControls.containsText("Voice casting…"))
        clipControls.close()

        let reopened = try ProductionProject.open(at: root)
        let persisted = try #require(reopened.assets.first { $0.id == role.id })
        #expect(persisted.voiceCasting?.chosenVoice?.voiceID == "Zephyr")
        #expect(persisted.voiceCasting?.approvedRecordingID == saved.id)
        #expect(try persisted.voiceCasting?.approvedRecording?.verifiedSource(in: root) != nil)
    }

    @Test func settingsShowsSinglePersistedVoiceCastingSettingEvenWithoutAdvancedUser() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults)
        session.advancedUser = false
        let controls = ShotControls(content: StudioSettingsView(session: session))
        defer { controls.close() }
        try await waitUntil { controls.containsText("Voice casting") }
        #expect(controls.containsText("Enabled"))
        #expect(controls.containsText("Advanced only"))
        #expect(controls.containsText("Disabled"))
    }

    @Test func endToEndCastingRoomAuditionsBothStubProvidersShortlistsChoosesAndApproves() async throws {
        let root = temporaryTestDirectory("voice-ui-e2e")
        let prefs = IsolatedDefaults()
        defer { try? FileManager.default.removeItem(at: root); prefs.remove() }

        var project = try ProductionProject.create(at: root, name: "Harbor")
        let role = project.newAsset(name: "Pilot", role: .character)
        try project.storeAsset(role)
        try project.saveVoiceAuditionScript(
            lines: ["Engines steady."],
            direction: "Dry studio, crisp diction.",
            language: "en",
            for: role.id
        )

        let session = makeTestSession(
            preferences: prefs.defaults,
            secrets: MemorySecretStore(["google": "stub-google-key", "openai": "stub-openai-key"])
        )
        session.production = project
        let (httpStub, realtimeStub) = makeStubTransports()

        var selectedRoleID: UUID? = role.id
        let view = VoiceCastingView(
            session: session,
            project: project,
            selectedRoleID: Binding(get: { selectedRoleID }, set: { selectedRoleID = $0 }),
            onClose: {},
            transport: httpStub,
            realtimeTransport: realtimeStub
        )
        let controls = ShotControls(content: view)
        defer { controls.close() }

        try await waitUntil { controls.containsText("Audition Zephyr with Gemini") }
        try await controls.press("Audition Zephyr with Gemini")
        try await waitUntil { session.production?.assets.first?.voiceCasting?.recordings.count == 1 }

        try await controls.press("☆ Shortlist for Pilot")
        try await waitUntil { session.production?.assets.first?.voiceCasting?.shortlistedVoices == ["Gemini:Zephyr"] }
        try await controls.press("Choose voice for Pilot")
        try await waitUntil { session.production?.assets.first?.voiceCasting?.chosenVoice?.voiceID == "Zephyr" }
        try await controls.press("Approve performance")
        try await waitUntil { session.production?.assets.first?.voiceCasting?.approvedRecordingID != nil }

        try await controls.press("Next voice →")
        try await waitUntil { controls.containsText("Audition Puck with Gemini") }
        try await controls.press("← Previous")
        try await waitUntil { controls.containsText("Audition Zephyr with Gemini") }
        try await controls.press("← Previous")
        try await waitUntil { controls.containsText("Audition cedar with OpenAI") }
        try await controls.press("Audition cedar with OpenAI")
        try await waitUntil { session.production?.assets.first?.voiceCasting?.recordings.count == 2 }

        session.demoMode = true
        try await waitUntil {
            controls.containsText("Demo mode is offline. Provider auditions are disabled and no accounts are accessed.")
        }

        let reopened = try ProductionProject.open(at: root)
        let casting = try #require(reopened.assets.first?.voiceCasting)
        #expect(casting.recordings.count == 2)
        #expect(casting.recordings.contains {
            $0.provider == .gemini && $0.requestedModel == "gemini-3.8-flash-tts"
                && $0.returnedModel == "gemini-3.8-flash-tts"
        })
        #expect(casting.recordings.contains {
            $0.provider == .openAI && $0.requestedModel == "gpt-realtime-2.1"
                && $0.returnedModel == "gpt-realtime-2.1"
        })
        #expect(casting.chosenVoice?.voiceID == "Zephyr")
        #expect(casting.approvedRecording?.voiceID == "Zephyr")
    }
}
