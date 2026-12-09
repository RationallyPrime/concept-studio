import Foundation
import PrevisCore
import Testing

struct DialogueDocumentTests {
    private let catalog: ContentCatalog
    private let recording = ScratchRecording(fileName: "scratch_abcdef012345.wav", duration: 0.25, peaks: [0.5])

    init() throws {
        catalog = try ContentCatalog.bundled()
    }

    @Test(arguments: [1, 2])
    func olderDocumentsCanBeEditedSavedAndReopened(version: Int) throws {
        let legacy = """
        {"version": \(version), "scenes": [{"id":"scene", "blocking":[{"id":"take"}],
          "shots":[{"id":"shot", "blockingTakeID":"take"}]}]}
        """
        var document = try JSONDecoder().decode(ShotsDocument.self, from: Data(legacy.utf8))
        var shot = try #require(document.scenes.first?.shots.first)
        #expect(shot.dialogue.isEmpty && shot.scratchAudio == nil)
        #expect(ShotsValidation.problems(in: document, catalog: catalog).isEmpty)

        shot.scratchAudio = recording
        shot.dialogue = [DialogueLine(id: "line", startFrame: 7, text: "  Yes.\n", recording: recording)]
        document.scenes[0].shots[0] = shot
        let saved = try JSONEncoder().encode(document)
        let reopened = try JSONDecoder().decode(ShotsDocument.self, from: saved)
        #expect(reopened == document)
        #expect(ShotsValidation.problems(in: reopened, catalog: catalog).isEmpty)
    }

    @Test func crossingACutWarnsButEndingExactlyAtTheCutIsValid() {
        var document = ShotsSamples.twoPersonWalk()
        var shot = document.scenes[0].shots[0]
        shot.editFrameCount = 12
        shot.dialogue = [DialogueLine(id: "line", startFrame: 6, text: "Wait", recording: recording)]
        document.scenes[0].shots = [shot]
        #expect(ShotsValidation.problems(in: document, catalog: catalog).isEmpty)

        document.scenes[0].shots[0].dialogue[0].startFrame = 7
        let problems = ShotsValidation.problems(in: document, catalog: catalog)
        #expect(problems.count == 1 && problems[0].severity == .warning)
        #expect(problems.first?.message.contains("scene cut") == true)
    }

    @Test func invalidSpeakersFramesIDsAndRecordingPathsPreventExport() {
        var document = ShotsSamples.twoPersonWalk()
        document.scenes[0].shots[0].dialogue = [
            DialogueLine(id: "line", speakerID: "missing", startFrame: -1, text: "Wait"),
            DialogueLine(id: "line", startFrame: 0, text: "Here"),
        ]
        var invalid = recording
        invalid.fileName = "../" + invalid.fileName
        document.scenes[0].shots[0].scratchAudio = invalid
        let errors = ShotsValidation.problems(in: document, catalog: catalog).filter { $0.severity == .error }
        #expect(errors.count == 4)
        #expect(errors.allSatisfy { $0.shotID == document.scenes[0].shots[0].id })
    }
}
