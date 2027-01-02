import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
private final class StubVoicePlaybackBackend: VoicePlaybackBackend {
    var scheduleCount = 0
    var scheduledFrames: [AVAudioFramePosition] = []
    var startCount = 0
    var pauseCount = 0
    var lastGainDB = 0.0
    var completion: (@MainActor () -> Void)?

    func load(url _: URL) throws -> (duration: Double, sampleRate: Double, length: AVAudioFramePosition) {
        (1.0, 24000, 24000)
    }

    func setGainDB(_ gainDB: Double) {
        lastGainDB = gainDB
    }

    func schedule(from frame: AVAudioFramePosition, onComplete: @escaping @MainActor () -> Void) {
        scheduleCount += 1
        scheduledFrames.append(frame)
        completion = onComplete
    }

    func startAndPlay() throws {
        startCount += 1
    }

    func pause() {
        pauseCount += 1
    }

    func stopNode() {}

    func stopAll() {
        completion = nil
    }

    func playedFramesSinceSchedule() -> AVAudioFramePosition? {
        12000
    }
}

@Suite("Voice casting review regression tests")
struct VoiceCastingReviewFixesTests {
    @MainActor @Test func playerReschedulesCompletedRecordingOnReplayAndResumesPausedWithoutRescheduling() {
        let backend = StubVoicePlaybackBackend()
        let player = VoiceCastingPlayer(backend: backend)
        let recID = UUID()
        let url = URL(fileURLWithPath: "/tmp/stub.wav")
        let format = VoiceAudioMetadata(
            codecName: "pcm_s16le",
            fileExtension: "wav",
            sampleRate: 24000,
            channels: 1,
            durationSeconds: 1.0,
            integratedLUFS: -22.0,
            peakDBFS: -8.0
        )
        var finishedIDs: [UUID] = []
        player.onPlaybackFinished = { finishedIDs.append($0) }

        player.togglePlayPause(url: url, recordingID: recID, audioFormat: format)
        #expect(player.isPlaying)
        #expect(!player.hasFinished)
        #expect(backend.scheduleCount == 1)
        #expect(backend.scheduledFrames == [0])
        #expect(abs(backend.lastGainDB - 6.0) < 0.01)

        // Pause and resume mid-playback must NOT reschedule.
        player.togglePlayPause(url: url, recordingID: recID, audioFormat: format)
        #expect(!player.isPlaying && !player.hasFinished)
        player.togglePlayPause(url: url, recordingID: recID, audioFormat: format)
        #expect(player.isPlaying && backend.scheduleCount == 1)

        // Natural completion marks hasFinished and notifies Auto-play callback.
        backend.completion?()
        #expect(!player.isPlaying && player.hasFinished)
        #expect(finishedIDs == [recID])

        // Pressing Play again after completion must reschedule from frame 0.
        player.togglePlayPause(url: url, recordingID: recID, audioFormat: format)
        #expect(player.isPlaying && !player.hasFinished)
        #expect(backend.scheduleCount == 2)
        #expect(backend.scheduledFrames == [0, 0])
        backend.completion?()
        #expect(finishedIDs == [recID, recID])
    }

    @Test func roleBundleRestoresChosenVoiceAndApprovedPerformance() async throws {
        let srcRoot = temporaryTestDirectory("voice-bundle-src")
        let exportDir = temporaryTestDirectory("voice-bundle-export")
        let destRoot = temporaryTestDirectory("voice-bundle-dest")
        defer {
            for dir in [srcRoot, exportDir, destRoot] {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        var src = try ProductionProject.create(at: srcRoot, name: "Harbor")
        let srcRole = src.newAsset(name: "Captain", role: .character)
        try src.storeAsset(srcRole)

        let wavA = VoiceCastingTests.makeWAV(amplitude: 0.20, seconds: 0.6)
        let wavB = VoiceCastingTests.makeWAV(amplitude: 0.30, seconds: 0.6)
        let recA = try src.saveVoiceAudition(
            VoiceAuditionResult(
                audioData: wavA,
                sha256: VoiceCastingTests.sha256(wavA),
                request: VoiceAuditionRequest(provider: .gemini, voiceID: "Zephyr", lines: ["Line A"], direction: "A"),
                provenance: VoiceAuditionProvenance(
                    requestedModel: "gemini-3.8-flash-tts",
                    returnedModel: "gemini-3.8-flash-tts",
                    apiVersion: "v1beta"
                ),
                recordedAt: Date(timeIntervalSince1970: 1_797_860_100),
                audioFormat: VoiceWAV.inspect(wavA)
            ),
            for: srcRole.id
        )
        let recB = try src.saveVoiceAudition(
            VoiceAuditionResult(
                audioData: wavB,
                sha256: VoiceCastingTests.sha256(wavB),
                request: VoiceAuditionRequest(provider: .openAI, voiceID: "cedar", lines: ["Line B"], direction: "B"),
                provenance: VoiceAuditionProvenance(
                    requestedModel: "gpt-realtime-2.1",
                    returnedModel: "gpt-realtime-2.1",
                    apiVersion: "v1"
                ),
                recordedAt: Date(timeIntervalSince1970: 1_797_860_200),
                audioFormat: VoiceWAV.inspect(wavB)
            ),
            for: srcRole.id
        )
        try src.toggleVoiceShortlist(VoiceCatalogEntry(provider: .gemini, voiceID: "Zephyr"), for: srcRole.id)
        try src.setChosenVoice(
            VoiceChoice(provider: .gemini, voiceID: "Zephyr", chosenAt: Date(timeIntervalSince1970: 1_797_860_300)),
            for: srcRole.id
        )
        try src.setApprovedVoicePerformance(recB.id, for: srcRole.id)

        let exportedRole = try #require(src.assets.first { $0.id == srcRole.id })
        let fullBundleURL = try VoiceCastingTransfer.exportRoleBundle(
            asset: exportedRole,
            productionName: src.name,
            from: srcRoot,
            to: exportDir
        )

        var dest = try ProductionProject.create(at: destRoot, name: "Imported Harbor")
        let destRole = dest.newAsset(name: "Captain", role: .character)
        try dest.storeAsset(destRole)
        let importedRecords = try await VoiceCastingTransfer.importJSON(
            jsonURL: fullBundleURL,
            roleName: destRole.name,
            into: &dest,
            assetID: destRole.id
        )
        #expect(importedRecords.count == 2)
        let restored = try #require(ProductionProject.open(at: destRoot).assets.first?.voiceCasting)
        #expect(restored.chosenVoice?.provider == .gemini)
        #expect(restored.chosenVoice?.voiceID == "Zephyr")
        #expect(restored.shortlistedVoices == ["Gemini:Zephyr"])
        #expect(restored.approvedRecording?.provider == .openAI)
        #expect(restored.approvedRecording?.voiceID == "cedar")
        #expect(restored.approvedRecording?.sha256 == recB.sha256)
        #expect(recA.id != recB.id)
    }

    @Test func choiceOnlyRoleBundleExportsAndImportsCleanly() async throws {
        let exportDir = temporaryTestDirectory("voice-bundle-choice-export")
        let choiceOnlyRoot = temporaryTestDirectory("voice-bundle-choice-only")
        let choiceOnlyDest = temporaryTestDirectory("voice-bundle-choice-only-dest")
        defer {
            for dir in [exportDir, choiceOnlyRoot, choiceOnlyDest] {
                try? FileManager.default.removeItem(at: dir)
            }
        }

        var choiceSrc = try ProductionProject.create(at: choiceOnlyRoot, name: "ChoiceOnly")
        let choiceRole = choiceSrc.newAsset(name: "Guide", role: .character)
        try choiceSrc.storeAsset(choiceRole)
        try choiceSrc.setChosenVoice(
            VoiceChoice(provider: .openAI, voiceID: "marin", chosenAt: Date(timeIntervalSince1970: 1_797_860_400)),
            for: choiceRole.id
        )
        try choiceSrc.toggleVoiceShortlist(VoiceCatalogEntry(provider: .openAI, voiceID: "marin"), for: choiceRole.id)
        let choiceBundleURL = try VoiceCastingTransfer.exportRoleBundle(
            asset: #require(choiceSrc.assets.first),
            productionName: choiceSrc.name,
            from: choiceOnlyRoot,
            to: exportDir
        )

        var choiceDest = try ProductionProject.create(at: choiceOnlyDest, name: "ChoiceDest")
        let choiceDestRole = choiceDest.newAsset(name: "Guide", role: .character)
        try choiceDest.storeAsset(choiceDestRole)
        let choiceRecords = try await VoiceCastingTransfer.importJSON(
            jsonURL: choiceBundleURL,
            roleName: choiceDestRole.name,
            into: &choiceDest,
            assetID: choiceDestRole.id
        )
        #expect(choiceRecords.isEmpty)
        let restoredChoice = try #require(ProductionProject.open(at: choiceOnlyDest).assets.first?.voiceCasting)
        #expect(restoredChoice.chosenVoice?.provider == .openAI)
        #expect(restoredChoice.chosenVoice?.voiceID == "marin")
        #expect(restoredChoice.shortlistedVoices == ["OpenAI:marin"])
    }

    @Test func shortlistOnlyRoleBundleExportsAndImportsCleanly() async throws {
        let exportDir = temporaryTestDirectory("voice-bundle-shortlist-export")
        let srcRoot = temporaryTestDirectory("voice-bundle-shortlist-src")
        let destRoot = temporaryTestDirectory("voice-bundle-shortlist-dest")
        defer {
            for dir in [exportDir, srcRoot, destRoot] {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        var src = try ProductionProject.create(at: srcRoot, name: "ShortlistOnly")
        let role = src.newAsset(name: "Narrator", role: .character)
        try src.storeAsset(role)
        let localVoice = VoiceCatalogEntry(provider: .local, voiceID: "Studio Actor: Take 1")
        try src.toggleVoiceShortlist(localVoice, for: role.id)
        try src.toggleVoiceShortlist(VoiceCatalogEntry(provider: .openAI, voiceID: "cedar"), for: role.id)
        let bundleURL = try VoiceCastingTransfer.exportRoleBundle(
            asset: #require(src.assets.first),
            productionName: src.name,
            from: srcRoot,
            to: exportDir
        )
        #expect(try VoiceCastingTransfer.requiredFolderGrants(for: [bundleURL]).isEmpty)

        var dest = try ProductionProject.create(at: destRoot, name: "ShortlistDest")
        let destRole = dest.newAsset(name: "Narrator", role: .character)
        try dest.storeAsset(destRole)
        let records = try await VoiceCastingTransfer.importJSON(
            jsonURL: bundleURL,
            roleName: destRole.name,
            into: &dest,
            assetID: destRole.id
        )
        #expect(records.isEmpty)
        let restored = try #require(ProductionProject.open(at: destRoot).assets.first?.voiceCasting)
        #expect(restored.shortlistedVoices == ["Local:Studio Actor: Take 1", "OpenAI:cedar"])
        #expect(restored.chosenVoice == nil)
        #expect(restored.availableVoices().contains(localVoice))
    }

    @Test func preparedImportMergesIntoLiveProjectWithoutOverwritingConcurrentEdits() async throws {
        let root = temporaryTestDirectory("voice-import-merge")
        let audioDir = temporaryTestDirectory("voice-import-audio")
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: audioDir)
        }
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let wavURL = audioDir.appendingPathComponent("ActorOne.wav")
        try VoiceCastingTests.makeWAV(amplitude: 0.25, seconds: 0.6).write(to: wavURL)

        var project = try ProductionProject.create(at: root, name: "Concurrent")
        let role = project.newAsset(name: "Lead", role: .character)
        try project.storeAsset(role)

        // Prepare asynchronously off the project, then mutate the live project before committing.
        let prepared = try await VoiceCastingTransfer.prepareLocalAudio(audioURL: wavURL)
        try project.toggleVoiceShortlist(VoiceCatalogEntry(provider: .gemini, voiceID: "Puck"), for: role.id)
        try project.setChosenVoice(VoiceChoice(provider: .gemini, voiceID: "Puck", chosenAt: Date()), for: role.id)

        _ = try VoiceCastingTransfer.apply(prepared, to: &project, assetID: role.id)
        let reopened = try #require(ProductionProject.open(at: root).assets.first?.voiceCasting)
        #expect(reopened.recordings.count == 1)
        #expect(reopened.recordings[0].voiceID == "ActorOne")
        #expect(reopened.shortlistedVoices == ["Gemini:Puck"])
        #expect(reopened.chosenVoice?.voiceID == "Puck")
    }

    @Test func audioInspectorPropagatesCancellationInsteadOfReturningFallback() async throws {
        let dir = temporaryTestDirectory("voice-inspect-cancel")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let wavURL = dir.appendingPathComponent("cancel.wav")
        try VoiceCastingTests.makeWAV(amplitude: 0.25, seconds: 0.6).write(to: wavURL)

        let task = Task {
            try await VoiceAudioInspector.inspect(url: wavURL)
        }
        task.cancel()
        await #expect(throws: CancellationError.self) {
            _ = try await task.value
        }
    }

    @MainActor @Test func jsonImportRequestsContainingFolderGrantAndDeduplicatesExportedFolderSelection() async throws {
        let srcRoot = temporaryTestDirectory("voice-grant-src")
        let exportDir = temporaryTestDirectory("voice-grant-export")
        let destRoot = temporaryTestDirectory("voice-grant-dest")
        let unrelatedDir = temporaryTestDirectory("voice-grant-other")
        defer {
            for dir in [srcRoot, exportDir, destRoot, unrelatedDir] {
                try? FileManager.default.removeItem(at: dir)
            }
        }
        try FileManager.default.createDirectory(at: unrelatedDir, withIntermediateDirectories: true)

        var src = try ProductionProject.create(at: srcRoot, name: "SandboxTest")
        let role = src.newAsset(name: "Scout", role: .character)
        try src.storeAsset(role)
        let wav = VoiceCastingTests.makeWAV(amplitude: 0.25, seconds: 0.6)
        let saved = try src.saveVoiceAudition(
            VoiceAuditionResult(
                audioData: wav,
                sha256: VoiceCastingTests.sha256(wav),
                request: VoiceAuditionRequest(
                    provider: .gemini,
                    voiceID: "Zephyr",
                    lines: ["Check."],
                    direction: "Low"
                ),
                provenance: VoiceAuditionProvenance(
                    requestedModel: "gemini-3.8-flash-tts",
                    returnedModel: "gemini-3.8-flash-tts",
                    apiVersion: "v1beta"
                ),
                recordedAt: Date(),
                audioFormat: VoiceWAV.inspect(wav)
            ),
            for: role.id
        )
        let updatedRole = try #require(src.assets.first { $0.id == role.id })
        let pair = try VoiceCastingTransfer.exportRecording(
            saved,
            asset: updatedRole,
            productionName: src.name,
            from: srcRoot,
            to: exportDir
        )
        let bundleDir = temporaryTestDirectory("voice-grant-bundle")
        defer { try? FileManager.default.removeItem(at: bundleDir) }
        let bundleURL = try VoiceCastingTransfer.exportRoleBundle(
            asset: updatedRole,
            productionName: src.name,
            from: srcRoot,
            to: bundleDir
        )

        // Standalone JSON sidecar or bundle requires a containing-folder grant.
        let expectedPairFolder = exportDir.resolvingSymlinksInPath().standardizedFileURL
        let expectedBundleFolder = bundleDir.resolvingSymlinksInPath().standardizedFileURL
        #expect(try VoiceCastingTransfer.requiredFolderGrants(for: [pair.metadataURL]) == [expectedPairFolder])
        #expect(try VoiceCastingTransfer.requiredFolderGrants(for: [bundleURL]) == [expectedBundleFolder])
        // Explicitly selecting both audio + sidecar, or selecting the folder directly, needs no extra grant.
        #expect(try VoiceCastingTransfer.requiredFolderGrants(for: [pair.audioURL, pair.metadataURL]).isEmpty)
        #expect(try VoiceCastingTransfer.requiredFolderGrants(for: [bundleDir]).isEmpty)

        // Granting an unrelated folder is refused; cancelling throws CancellationError; granting folder succeeds.
        #expect(throws: StudioError.self) {
            _ = try VoiceCastingTransfer.requestFolderGrantsIfNeeded(for: [bundleURL]) { _, _ in unrelatedDir }
        }
        #expect(throws: CancellationError.self) {
            _ = try VoiceCastingTransfer.requestFolderGrantsIfNeeded(for: [bundleURL]) { _, _ in nil }
        }
        let granted = try VoiceCastingTransfer.requestFolderGrantsIfNeeded(for: [bundleURL]) { folder, _ in folder }
        #expect(granted == [expectedBundleFolder])

        // Importing the exported bundle folder directly prepares the bundle without duplicating its audio files.
        let prepared = try await VoiceCastingTransfer.prepareFiles([bundleDir], roleName: "Scout")
        var dest = try ProductionProject.create(at: destRoot, name: "Dest")
        let destRole = dest.newAsset(name: "Scout", role: .character)
        try dest.storeAsset(destRole)
        for batch in prepared {
            _ = try VoiceCastingTransfer.apply(batch, to: &dest, assetID: destRole.id)
        }
        let importedCount = try #require(ProductionProject.open(at: destRoot).assets.first?.voiceCasting?.recordings
            .count)
        #expect(importedCount == 1)
    }
}
