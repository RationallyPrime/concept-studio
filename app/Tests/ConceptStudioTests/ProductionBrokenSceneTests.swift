@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@MainActor
@Suite("One bad scene does not block the production")
struct ProductionBrokenSceneTests {
    private func snapshot(_ folder: URL) throws -> [String: Data] {
        var files: [String: Data] = [:]
        let walker = try #require(FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil))
        for case let url as URL in walker where !url.hasDirectoryPath {
            files[String(url.path.dropFirst(folder.path.count))] = try Data(contentsOf: url)
        }
        return files
    }

    private func takeRecord(queued: TimeInterval, shot: String) -> TakeRecord {
        let request = TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: 9, graph: [:])
        var take = TakeRecord(takeID: UUID(), shotID: shot, sceneRevision: 1, request: request, inputs: [])
        take.execution.queuedAt = Date(timeIntervalSince1970: queued)
        return take
    }

    @Test func badScenesAreListedReadOnlyAndTheirFilesAreNeverTouched() throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        var project = try ProductionProject.create(at: directory)
        let good = try project.createScene(named: "Good")
        let unreadable = try project.createScene(named: "Unreadable")
        let future = try project.createScene(named: "Future")
        try Data("{ not json".utf8).write(to: project.shotsURL(for: unreadable.id))
        var planning = try #require(
            JSONSerialization.jsonObject(with: Data(contentsOf: project.shotsURL(for: future.id))) as? [String: Any]
        )
        planning["version"] = ShotsDocument.currentVersion + 1
        try JSONSerialization.data(withJSONObject: planning).write(to: project.shotsURL(for: future.id))
        let folders = [unreadable.id, future.id].map { directory.appendingPathComponent("scenes/\($0)") }
        let before = try folders.map(snapshot)

        var opened = try ProductionProject.open(at: directory)
        #expect(opened.scenes.map(\.id) == [good.id])
        #expect(Set(opened.brokenScenes.map(\.id)) == [unreadable.id, future.id])
        let reasons = Dictionary(uniqueKeysWithValues: opened.brokenScenes.map { ($0.id, $0.reason) })
        #expect(reasons[unreadable.id]?.contains("could not be read") == true)
        #expect(reasons[future.id]?.contains("newer ConceptStudio") == true)

        // The good scene still edits and saves.
        #expect(opened.isSceneWritable(good.id))
        try opened.requireWritableScene(good.id)
        try opened.addToScene(shotID: good.shots[0].id, sceneID: good.id)
        #expect(try opened.edit(for: good.id).placements.count == 1)

        for broken in opened.brokenScenes {
            #expect(!opened.isSceneWritable(broken.id))
            // Submissions and renders gate on this; edits start by reading the edit.
            #expect(throws: StudioError.self) { try opened.requireWritableScene(broken.id) }
            #expect(throws: StudioError.self) { _ = try opened.edit(for: broken.id) }
            #expect(throws: StudioError.self) { try opened.addToScene(shotID: "any", sceneID: broken.id) }
            #expect(throws: StudioError.self) {
                try opened.saveEdit(SceneEdit(), replacing: SceneEdit(), for: broken.id)
            }
            #expect(throws: StudioError.self) {
                try opened.saveTake(takeRecord(queued: 1, shot: "any"), sceneID: broken.id)
            }
        }
        try opened.reloadScenes()
        #expect(try folders.map(snapshot) == before)
    }
}
