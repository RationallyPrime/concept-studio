import AVFoundation
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct ShotsDialogueEditingTests {
    @Test func importedRecordingsSurviveUndoRedoAndReopen() async throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try makeRecording(in: project)
        let original = try Data(contentsOf: source)
        let url = ShotsDocumentFile.url(in: project)
        let store = try ShotsStore(catalog: .bundled(), document: ShotsSamples.twoPersonWalk(), saveURL: url)
        let shot = try #require(store.currentShot)
        let line = DialogueLine(id: "dialogue_one", startFrame: 12, text: "Hold.")
        try store.perform(.setDialogue(shot.id, [line]))
        try await store.importScratchAudio(from: source, shotID: shot.id, lineID: nil)
        try await store.importScratchAudio(from: source, shotID: shot.id, lineID: line.id)
        try FileManager.default.removeItem(at: source)

        let folder = url.deletingLastPathComponent().appendingPathComponent("shots-audio")
        let clips = try #require(store.currentShot).audioClips
        #expect(clips.map(\.startFrame) == [0, 12])
        #expect(Set(clips.map(\.recording.fileName)).count == 2)
        for (recording, _) in clips {
            #expect(recording.duration == 0.125)
            #expect(recording.peaks.max() == 0.5)
            #expect(try Data(contentsOf: folder.appendingPathComponent(recording.fileName)) == original)
        }
        store.undo()
        #expect(store.currentShot?.dialogue == [line])
        store.redo()
        #expect(store.currentShot?.dialogue.first?.recording == clips.last?.recording)
        try store.flush()
        #expect(try ShotsDocumentFile.load(from: url).document == store.document)
    }

    @Test func editingDialogueKeepsTheWrittenPromptAndMarksItOlderThanTheShot() throws {
        let store = try ShotsStore(catalog: .bundled(), document: ShotsSamples.twoPersonWalk(), saveURL: nil)
        let shot = try #require(store.currentShot)
        let speaker = try #require(store.currentScene?.entities.first)
        let revision = try #require(store.currentScene?.revision)
        let prompt = ShotPrompt(text: "A written prompt.", sceneRevision: revision, writtenBy: "template")
        try store.perform(.setPrompt(shot.id, prompt))
        let line = DialogueLine(id: "dialogue_one", speakerID: speaker.id, startFrame: 12, text: "Hold.")
        try store.perform(.setDialogue(shot.id, [line]))
        #expect(store.currentShot?.prompt == prompt)
        #expect(try #require(store.currentScene?.revision) > prompt.sceneRevision)
        try store.perform(.deleteEntities([speaker.id]))
        #expect(store.currentShot?.prompt == prompt)
        #expect(store.currentShot?.dialogue.first?.speakerID == nil)
    }

    @Test func rejectedAttachmentLeavesNoFileOrUndoEntry() async throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try makeRecording(in: project)
        var document = ShotsSamples.twoPersonWalk()
        // An invalid but decodable edit length causes the command itself to fail validation.
        document.scenes[0].shots[0].editFrameCount = 0
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: ShotsDocumentFile.url(in: project))
        let shot = try #require(store.currentShot)
        await #expect(throws: ShotsError.self) {
            try await store.importScratchAudio(from: source, shotID: shot.id, lineID: nil)
        }
        #expect(store.document == document)
        #expect(!store.canUndo)
        let folder = try #require(store.audioDirectory)
        #expect(!FileManager.default.fileExists(atPath: folder.path))
    }

    @Test func cancellingAnImportLeavesTheRecordingAndDocumentUntouched() async throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try makeRecording(in: project)
        let document = ShotsSamples.twoPersonWalk()
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: ShotsDocumentFile.url(in: project))
        let shot = try #require(store.currentShot)
        let task = Task { try await store.importScratchAudio(from: source, shotID: shot.id, lineID: nil) }
        task.cancel()
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(store.document == document && !store.canUndo)
        #expect(try !FileManager.default.fileExists(atPath: #require(store.audioDirectory).path))
    }

    @Test func failedFileWriteLeavesDocumentAndHistoryUntouched() async throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let source = try makeRecording(in: project)
        let document = ShotsSamples.twoPersonWalk()
        let url = ShotsDocumentFile.url(in: project)
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: url)
        // A file in the place of the directory makes the copy fail, after validation succeeds.
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let folder = try #require(store.audioDirectory)
        try Data().write(to: folder)
        let shot = try #require(store.currentShot)
        await #expect(throws: (any Error).self) {
            try await store.importScratchAudio(from: source, shotID: shot.id, lineID: nil)
        }
        #expect(store.document == document)
        #expect(!store.canUndo)
        #expect(try Data(contentsOf: folder).isEmpty)
    }

    @Test func copyingRemapsDialogueAndRemovingTheSpeakerKeepsTheLine() throws {
        let document = ShotsSamples.twoPersonWalk()
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: nil)
        let scene = try #require(store.currentScene)
        let shot = try #require(store.currentShot)
        let speaker = try #require(scene.entities.first)
        let recording = ScratchRecording(fileName: "scratch_000000000001.wav", duration: 1)
        let line = DialogueLine(id: "line", speakerID: speaker.id, startFrame: 5, text: "Here.", recording: recording)
        try store.perform(.setDialogue(shot.id, [line]))
        try store.copyShot(shot.id)
        let duplicated = try #require(store.currentShot?.dialogue.first)
        #expect(duplicated.id != line.id)
        #expect(duplicated.speakerID == speaker.id)
        #expect(duplicated.recording == line.recording)

        try store.copyScene(scene.id)
        let copied = try #require(store.currentShot?.dialogue.first)
        let copiedSpeaker = try #require(store.currentScene?.entities.first)
        #expect(copied.speakerID == copiedSpeaker.id)
        #expect(copiedSpeaker.id != speaker.id)
        #expect(copied.id != line.id)
        try store.perform(.deleteEntities([copiedSpeaker.id]))
        var expected = copied
        expected.speakerID = nil
        #expect(store.currentShot?.dialogue == [expected])
        store.undo()
        #expect(store.currentShot?.dialogue == [copied])
    }

    private func makeRecording(in folder: URL) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("voice.wav")
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 8000, channels: 1))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1000))
        buffer.frameLength = 1000
        let samples = try #require(buffer.floatChannelData?[0])
        for i in 0 ..< Int(buffer.frameLength) {
            samples[i] = 0.5
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
        return url
    }
}
