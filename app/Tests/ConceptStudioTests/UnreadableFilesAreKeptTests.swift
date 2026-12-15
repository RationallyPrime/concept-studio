import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// A file this version cannot read is never written over, renamed or removed: the bytes and the folder stay as found.
/// The Shots file is covered in ShotsDocumentFileTests.
@MainActor
struct UnreadableFilesAreKeptTests {
    private func names(in folder: URL) throws -> [String] {
        try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
    }

    @Test func cockpitControlsThatCannotBeReadAreNotSavedOver() throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let folder = project.appending(path: ".conceptstudio/cockpit")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "controls.json")
        let bytes = Data(#"{"15.seed": 7, "kept-marker": "#.utf8)
        try bytes.write(to: file)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let run = H3CockpitRun(project: project, preferences: prefs, graphURL: project.appending(path: "absent"))
        #expect(!run.problem.isEmpty)
        run.problem = ""
        try run.setValue(.string("A new line."), for: #require(run.field("111.prompt")))
        #expect(run.problem.contains("could not be read"))
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try names(in: folder) == ["controls.json"])
    }

    @Test func projectStateThatCannotBeReadIsNotSavedOverButAMissingOneIsCreated() throws {
        let project = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: project) }
        let file = ProjectAppState.url(in: project)
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        let bytes = Data(#"{"referenceConfigs":"kept-marker"}"#.utf8)
        try bytes.write(to: file)
        var state = ProjectAppState.load(from: project)
        state.includeUncaptioned = true
        #expect(throws: StudioError.self) { try state.save(to: project) }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try names(in: file.deletingLastPathComponent()) == [file.lastPathComponent])

        try FileManager.default.removeItem(at: file)
        try state.save(to: project)
        #expect(ProjectAppState.load(from: project).includeUncaptioned)
    }

    @Test func aPlanInAnOlderVersionIsNotOpenedOrWritten() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Rain")
        let shot = scene.shots[0]
        let sceneID = scene.id
        let folder = root.appending(path: "scenes/\(sceneID)/shots/\(shot.id)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "plan.json")
        let bytes = Data(#"{"version":4,"writtenShot":"kept-marker","routes":[],"branches":[],"controls":{}}"#.utf8)
        try bytes.write(to: file)
        #expect {
            try project.plan(sceneID: sceneID, shot: shot)
        } throws: { $0.localizedDescription.contains("plan.json") }
        #expect(try Data(contentsOf: file) == bytes)
        #expect(try names(in: folder) == ["plan.json"])
    }
}
