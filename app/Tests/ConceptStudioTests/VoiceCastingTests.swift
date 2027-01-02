import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import Testing

@Suite("Voice casting persistence, loudness, transfer and guards")
struct VoiceCastingTests {
    static func makeWAV(amplitude: Double, seconds: Double = 0.8, sampleRate: Int = 24000) -> Data {
        let frames = Int(Double(sampleRate) * seconds)
        var pcm = Data(capacity: frames * 2)
        for index in 0 ..< frames {
            let value = sin(2 * Double.pi * 440 * Double(index) / Double(sampleRate)) * amplitude
            var sample = Int16(max(-32767, min(32767, (value * 32767).rounded()))).littleEndian
            withUnsafeBytes(of: &sample) { pcm.append(contentsOf: $0) }
        }
        return VoiceWAV.encodePCM16Mono(pcm, sampleRate: sampleRate)
    }

    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private func makeAuditionResult(
        provider: VoiceCastingProvider,
        voiceID: String,
        lines: [String],
        direction: String,
        wav: Data
    ) throws -> VoiceAuditionResult {
        let format = try VoiceWAV.inspect(wav)
        let request = VoiceAuditionRequest(
            provider: provider,
            voiceID: voiceID,
            lines: lines,
            direction: direction,
            language: "en"
        )
        let provenance = VoiceAuditionProvenance(
            requestedModel: provider.requestedModel ?? "local-import",
            returnedModel: provider.requestedModel,
            apiVersion: provider.apiVersion ?? "local",
            endpoint: provider.endpointName,
            requestID: "req-\(voiceID)"
        )
        return VoiceAuditionResult(
            audioData: wav,
            sha256: Self.sha256(wav),
            request: request,
            provenance: provenance,
            recordedAt: Date(timeIntervalSince1970: 1_797_860_100),
            audioFormat: format
        )
    }

    @MainActor @Test func availabilitySettingDefaultsToEnabledPersistsAndObeysAdvancedToggle() {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let session = makeTestSession(preferences: prefs.defaults)
        #expect(session.voiceCastingAvailability == .enabled)
        #expect(session.showsVoiceCasting)

        session.voiceCastingAvailability = .advancedOnly
        session.advancedUser = false
        #expect(!session.showsVoiceCasting)
        session.advancedUser = true
        #expect(session.showsVoiceCasting)

        let reopened = makeTestSession(preferences: prefs.defaults)
        #expect(reopened.voiceCastingAvailability == .advancedOnly)
        #expect(reopened.showsVoiceCasting)

        reopened.voiceCastingAvailability = .disabled
        #expect(!reopened.showsVoiceCasting)
        let reopenedDisabled = makeTestSession(preferences: prefs.defaults)
        #expect(reopenedDisabled.voiceCastingAvailability == .disabled)
        #expect(!reopenedDisabled.showsVoiceCasting)
    }

    @Test func portableProjectAssetsSurviveRelocationSeparateChoiceFromApprovalAndCopyCleanly() throws {
        let root = temporaryTestDirectory("voice-casting-portable")
        let moved = temporaryTestDirectory("voice-casting-moved")
        let copiedRoot = temporaryTestDirectory("voice-casting-copy")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: moved)
            try? FileManager.default.removeItem(at: copiedRoot)
        }
        var project = try ProductionProject.create(at: root, name: "Harbor Study")
        let lead = project.newAsset(name: "Captain", role: .character)
        let mate = project.newAsset(name: "Navigator", role: .character)
        try project.storeAsset(lead)
        try project.storeAsset(mate)

        let geminiWAV = Self.makeWAV(amplitude: 0.25)
        let openAIWAV = Self.makeWAV(amplitude: 0.35)
        let recGemini = try project.saveVoiceAudition(
            makeAuditionResult(
                provider: .gemini,
                voiceID: "Zephyr",
                lines: ["Cast off the bow line."],
                direction: "Low and steady.",
                wav: geminiWAV
            ),
            for: lead.id
        )
        let recOpenAI = try project.saveVoiceAudition(
            makeAuditionResult(
                provider: .openAI,
                voiceID: "cedar",
                lines: ["Cast off the bow line."],
                direction: "Low and steady.",
                wav: openAIWAV
            ),
            for: lead.id
        )

        // Shortlists are per-role and persistent.
        try project.toggleVoiceShortlist(VoiceCatalogEntry(provider: .gemini, voiceID: "Zephyr"), for: lead.id)
        try project.toggleVoiceShortlist(VoiceCatalogEntry(provider: .openAI, voiceID: "alloy"), for: mate.id)

        // Chosen voice is independent from a specific approved performance.
        try project.setChosenVoice(
            VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date(timeIntervalSince1970: 1_797_860_200)),
            for: lead.id
        )
        try project.setApprovedVoicePerformance(recOpenAI.id, for: lead.id)

        // Simulate moving the production folder to another Mac.
        try FileManager.default.moveItem(at: root, to: moved)

        let reopened = try ProductionProject.open(at: moved)
        let reopenedLead = try #require(reopened.assets.first { $0.id == lead.id })
        let reopenedMate = try #require(reopened.assets.first { $0.id == mate.id })
        let leadCasting = try #require(reopenedLead.voiceCasting)
        let mateCasting = try #require(reopenedMate.voiceCasting)

        #expect(leadCasting.chosenVoice?.provider == .gemini)
        #expect(leadCasting.chosenVoice?.voiceID == "Zephyr")
        #expect(leadCasting.approvedRecordingID == recOpenAI.id)
        #expect(leadCasting.approvedRecording?.voiceID == "cedar")
        #expect(leadCasting.shortlistedVoices == ["Gemini:Zephyr"])
        #expect(mateCasting.shortlistedVoices == ["OpenAI:alloy"])
        #expect(leadCasting.recordings.count == 2)
        #expect(!recGemini.audioRelativePath.hasPrefix("/"))

        let verifiedAudio = try #require(leadCasting.approvedRecording).verifiedSource(in: moved)
        #expect(try Data(contentsOf: verifiedAudio) == openAIWAV)

        // Copy character to a separate production and confirm independent portable audio bytes.
        var copyProject = try ProductionProject.create(at: copiedRoot, name: "Harbor Sequel")
        let copiedLead = try copyProject.copyAsset(reopenedLead, from: moved, build: nil)
        try FileManager.default.removeItem(at: moved)
        let reopenedCopy = try ProductionProject.open(at: copiedRoot)
        let persistedCopy = try #require(reopenedCopy.assets.first { $0.id == copiedLead.id })
        let copyApproved = try #require(persistedCopy.voiceCasting?.approvedRecording)
        #expect(try Data(contentsOf: copyApproved.verifiedSource(in: copiedRoot)) == openAIWAV)

        // Tampering with stored audio is caught by SHA-256 verification.
        let storedURL = try copyApproved.source(in: copiedRoot)
        try Data("tampered".utf8).write(to: storedURL)
        #expect(throws: StudioError.self) {
            _ = try copyApproved.verifiedSource(in: copiedRoot)
        }
    }

    @Test func loudnessInspectionAndMatcherConvergeQuietAndLoudFixturesWithoutClipping() async throws {
        let dir = temporaryTestDirectory("voice-loudness")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let quietURL = dir.appendingPathComponent("quiet.wav")
        let loudURL = dir.appendingPathComponent("loud.wav")
        try Self.makeWAV(amplitude: 0.04, seconds: 1.0).write(to: quietURL)
        try Self.makeWAV(amplitude: 0.60, seconds: 1.0).write(to: loudURL)

        let quietFormat = try await VoiceAudioInspector.inspect(url: quietURL)
        let loudFormat = try await VoiceAudioInspector.inspect(url: loudURL)
        let quietLUFS = try #require(quietFormat.integratedLUFS)
        let loudLUFS = try #require(loudFormat.integratedLUFS)
        #expect(loudLUFS > quietLUFS + 15)

        let quietGain = VoiceLoudnessMatcher.gainDB(for: quietFormat)
        let loudGain = VoiceLoudnessMatcher.gainDB(for: loudFormat)
        #expect(quietGain > 0)
        #expect(loudGain < 0)

        let matchedQuiet = quietLUFS + quietGain
        let matchedLoud = loudLUFS + loudGain
        #expect(abs(matchedQuiet - matchedLoud) < 1.5)
        if let loudPeak = loudFormat.peakDBFS {
            #expect(loudPeak + loudGain <= VoiceLoudnessMatcher.maxPeakDBFS + 0.01)
        }
    }

    @Test func localExportAndImportPreserveAudioDigestMetadataAndRefuseTampering() async throws {
        let root = temporaryTestDirectory("voice-transfer-src")
        let exportDir = temporaryTestDirectory("voice-transfer-export")
        let destRoot = temporaryTestDirectory("voice-transfer-dest")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: exportDir)
            try? FileManager.default.removeItem(at: destRoot)
        }
        var source = try ProductionProject.create(at: root, name: "Signal")
        let role = source.newAsset(name: "Operator", role: .character)
        try source.storeAsset(role)

        let wav = Self.makeWAV(amplitude: 0.28, seconds: 0.8)
        let saved = try source.saveVoiceAudition(
            makeAuditionResult(
                provider: .gemini,
                voiceID: "Orus",
                lines: ["Signal clear.", "Proceed to gate two."],
                direction: "Calm radio voice.",
                wav: wav
            ),
            for: role.id
        )
        try source.toggleVoiceShortlist(VoiceCatalogEntry(provider: .gemini, voiceID: "Orus"), for: role.id)
        try source.setChosenVoice(VoiceChoice(provider: .gemini, voiceID: "Orus", chosenAt: Date()), for: role.id)
        try source.setApprovedVoicePerformance(saved.id, for: role.id)

        let updatedRole = try #require(source.assets.first { $0.id == role.id })
        let exportedPair = try VoiceCastingTransfer.exportRecording(
            saved,
            asset: updatedRole,
            productionName: source.name,
            from: root,
            to: exportDir
        )
        #expect(try Data(contentsOf: exportedPair.audioURL) == wav)
        let bundleURL = try VoiceCastingTransfer.exportRoleBundle(
            asset: updatedRole,
            productionName: source.name,
            from: root,
            to: exportDir
        )

        var target = try ProductionProject.create(at: destRoot, name: "Signal Import")
        let targetRole = target.newAsset(name: "Operator", role: .character)
        try target.storeAsset(targetRole)

        // Import audio with auto-discovered sidecar JSON.
        let importedSingle = try #require(await VoiceCastingTransfer.importLocalAudio(
            audioURL: exportedPair.audioURL,
            into: &target,
            assetID: targetRole.id
        ).first)
        #expect(importedSingle.provider == .gemini)
        #expect(importedSingle.voiceID == "Orus")
        #expect(importedSingle.requestedModel == "gemini-3.8-flash-tts")
        #expect(importedSingle.returnedModel == "gemini-3.8-flash-tts")
        #expect(importedSingle.apiVersion == "v1beta")
        #expect(importedSingle.lines == ["Signal clear.", "Proceed to gate two."])
        #expect(importedSingle.direction == "Calm radio voice.")
        #expect(importedSingle.sha256 == saved.sha256)

        // Import role bundle JSON.
        let importedBundle = try await VoiceCastingTransfer.importJSON(
            jsonURL: bundleURL,
            roleName: targetRole.name,
            into: &target,
            assetID: targetRole.id
        )
        #expect(importedBundle.count == 1)
        #expect(target.assets.first?.voiceCasting?.shortlistedVoices.contains("Gemini:Orus") == true)

        // Tampered audio against sidecar SHA-256 must be refused.
        try Self.makeWAV(amplitude: 0.1, seconds: 0.5).write(to: exportedPair.audioURL)
        await #expect(throws: StudioError.self) {
            _ = try await VoiceCastingTransfer.importLocalAudio(
                audioURL: exportedPair.audioURL,
                metadataURL: exportedPair.metadataURL,
                into: &target,
                assetID: targetRole.id
            )
        }
    }

    @Test func readOnlyProductionRefusesMutationsWhileAllowingVerificationAndExport() throws {
        let root = temporaryTestDirectory("voice-readonly")
        let exportDir = temporaryTestDirectory("voice-readonly-export")
        let fm = FileManager.default
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: root.path)
            try? fm.setAttributes(
                [.posixPermissions: 0o644],
                ofItemAtPath: ProjectFolderKind.production.recordURL(in: root).path
            )
            try? fm.removeItem(at: root)
            try? fm.removeItem(at: exportDir)
        }
        var project = try ProductionProject.create(at: root, name: "Locked")
        let role = project.newAsset(name: "Watcher", role: .character)
        try project.storeAsset(role)
        let wav = Self.makeWAV(amplitude: 0.25)
        let saved = try project.saveVoiceAudition(
            makeAuditionResult(provider: .openAI, voiceID: "echo", lines: ["Hold."], direction: "Firm.", wav: wav),
            for: role.id
        )

        try fm.setAttributes(
            [.posixPermissions: 0o444],
            ofItemAtPath: ProjectFolderKind.production.recordURL(in: root).path
        )
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: root.path)

        var locked = try ProductionProject.open(at: root)
        #expect(!locked.isWritable)
        #expect(throws: StudioError.self) {
            try locked.toggleVoiceShortlist(VoiceCatalogEntry(provider: .openAI, voiceID: "echo"), for: role.id)
        }
        #expect(throws: StudioError.self) {
            try locked.setChosenVoice(VoiceChoice(provider: .openAI, voiceID: "echo", chosenAt: Date()), for: role.id)
        }
        #expect(throws: StudioError.self) {
            try locked.setApprovedVoicePerformance(saved.id, for: role.id)
        }
        let lockedRole = try #require(locked.assets.first { $0.id == role.id })
        let exported = try VoiceCastingTransfer.exportRecording(
            saved,
            asset: lockedRole,
            productionName: locked.name,
            from: root,
            to: exportDir
        )
        #expect(try Data(contentsOf: exported.audioURL) == wav)
    }

    @Test func legacyProductionWithoutVoiceCastingDecodesCleanly() throws {
        let root = temporaryTestDirectory("voice-legacy")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root, name: "Legacy")
        let character = project.newAsset(name: "Nora", role: .character)
        try project.storeAsset(character)

        let recordURL = ProjectFolderKind.production.recordURL(in: root)
        let raw = try Data(contentsOf: recordURL)
        let text = try #require(String(data: raw, encoding: .utf8))
        #expect(!text.contains("voiceCasting"))

        let reopened = try ProductionProject.open(at: root)
        #expect(reopened.assets.count == 1)
        #expect(reopened.assets[0].voiceCasting == nil)
    }
}
