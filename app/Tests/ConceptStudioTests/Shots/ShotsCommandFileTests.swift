import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
struct ShotsCommandFileTests {
    private let addScene = ShotsCommand.addScene(
        id: "scene", name: "Courtyard", takeID: "take", shotID: "shot", cameraMarkID: "camera"
    )

    @Test func commandFileCreatesANativeProjectAndEditsItAfterTheEditorSaves() async throws {
        let folder = temporaryTestDirectory("shots-cli")
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("project")
        let script = folder.appendingPathComponent("commands.json")
        let catalog = try ContentCatalog.bundled()
        let commands: [ShotsCommand] = [
            addScene,
            .addEntity("scene", PrevisEntity(
                id: "squad", assetID: "person.man", name: "Squad",
                placement: Placement(position: .zero, heading: 0, scale: 1),
                formation: Formation(rows: 3, columns: 7, rowSpacing: 0.8, columnSpacing: 0.8)
            )),
            .setDialogue("shot", [DialogueLine(id: "line", startFrame: 2, text: "  Hold there.  ")]),
        ]
        try AtomicFile.write(JSONEncoder().encode(commands), to: script)
        let url = try ShotsCommandFile.apply(script, to: project, catalog: catalog)
        let opened = try await StudioProject.open(at: project)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        session.loadShots(for: opened)
        let store = try #require(session.shots)
        #expect(store.currentScene?.entities.first?.formation?.rows == 3)
        #expect(store.currentScene?.entities.first?.formation?.columns == 7)
        #expect(store.currentShot?.dialogue.first?.text == "  Hold there.  ")
        try store.perform(.renameShot("shot", name: "Wide"))
        try store.flush()

        let recording = ScratchRecording(fileName: "scratch_000000000001.wav", duration: 1)
        try JSONEncoder().encode([ShotsCommand.setScratchAudio("shot", recording)]).write(to: script)
        try ShotsCommandFile.apply(script, to: project, catalog: catalog)
        let shot = try #require(ShotsDocumentFile.load(from: url).document.scenes.first?.shots.first)
        #expect(shot.name == "Wide")
        #expect(shot.scratchAudio == recording)
        #expect(shot.dialogue == store.currentShot?.dialogue)
    }

    @Test(arguments: [false, true])
    func validationFailureDoesNotWriteAnyPartOfTheBatch(existing: Bool) throws {
        let folder = temporaryTestDirectory("shots-cli")
        defer { try? FileManager.default.removeItem(at: folder) }
        let project = folder.appendingPathComponent("project")
        let script = folder.appendingPathComponent("commands.json")
        let catalog = try ContentCatalog.bundled()
        let url = ShotsDocumentFile.url(in: project)
        if existing {
            try AtomicFile.write(JSONEncoder().encode([addScene]), to: script)
            try ShotsCommandFile.apply(script, to: project, catalog: catalog)
        }
        let before = existing ? try Data(contentsOf: url) : nil
        let commands: [ShotsCommand] = [
            existing ? .renameShot("shot", name: "Changed") : addScene,
            .setEditFrameCount("shot", 0),
        ]
        try AtomicFile.write(JSONEncoder().encode(commands), to: script)
        #expect(throws: ShotsError.self) {
            try ShotsCommandFile.apply(script, to: project, catalog: catalog)
        }
        if let before {
            #expect(try Data(contentsOf: url) == before)
        } else {
            #expect(!FileManager.default.fileExists(atPath: project.path))
        }
    }

    @Test func olderDocumentCanBeEditedInPlace() throws {
        let project = temporaryTestDirectory("shots-cli")
        defer { try? FileManager.default.removeItem(at: project) }
        let url = ShotsDocumentFile.url(in: project)
        let script = project.appendingPathComponent("commands.json")
        try AtomicFile.write(text: #"{"version":1,"scenes":[{"id":"scene","name":"Old"}]}"#, to: url)
        try AtomicFile.write(text: #"[{"renameScene":{"_0":"scene","name":"New"}}]"#, to: script)
        try ShotsCommandFile.apply(script, to: project, catalog: .bundled())
        let document = try ShotsDocumentFile.load(from: url).document
        #expect(document.version == 1)
        #expect(document.scenes.first?.name == "New")
    }

    @Test(arguments: ["unfinished JSON", #"{"version":999,"scenes":"future format"}"#])
    func unreadableOrNewerDocumentStaysInPlace(original: String) throws {
        let project = temporaryTestDirectory("shots-cli")
        defer { try? FileManager.default.removeItem(at: project) }
        let url = ShotsDocumentFile.url(in: project)
        let script = project.appendingPathComponent("commands.json")
        try AtomicFile.write(text: original, to: url)
        try AtomicFile.write(JSONEncoder().encode([addScene]), to: script)
        #expect(throws: (any Error).self) {
            try ShotsCommandFile.apply(script, to: project, catalog: .bundled())
        }
        #expect(try Data(contentsOf: url) == Data(original.utf8))
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path)
            == ["shots.json"])
        #expect(!FileManager.default.fileExists(atPath: project.appendingPathComponent("job.yaml").path))
    }
}
