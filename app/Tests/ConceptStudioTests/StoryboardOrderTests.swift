@testable import ConceptStudio
import Foundation
import Testing

struct StoryboardOrderTests {
    @Test func scenesKeepTheOrderTheyWereMadeInAndTheOrderTheyAreMovedTo() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        for name in ["Rooftop", "Arrival", "Morning"] {
            _ = try project.createScene(named: name)
        }
        #expect(project.scenes.map(\.name) == ["Rooftop", "Arrival", "Morning"])

        let ids = project.scenes.map(\.id)
        try project.moveScene(ids[2], before: ids[0])
        #expect(project.scenes.map(\.name) == ["Morning", "Rooftop", "Arrival"])
        try project.moveScene(ids[2], before: nil)
        try project.moveScene(ids[0], before: ids[2])
        #expect(project.scenes.map(\.name) == ["Arrival", "Rooftop", "Morning"])
        #expect(try ProductionProject.open(at: root).scenes.map(\.name) == ["Arrival", "Rooftop", "Morning"])
    }

    @Test func aFilmWithoutASavedOrderOpensByNameAndAnUnreadableSceneKeepsItsPlace() throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        for name in ["Scene 10", "Scene 2", "Scene 1"] {
            _ = try project.createScene(named: name)
        }
        let file = root.appendingPathComponent("production.json")
        var saved = try #require(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        saved["storyboard"] = nil
        try JSONSerialization.data(withJSONObject: saved).write(to: file)
        project = try ProductionProject.open(at: root)
        #expect(project.scenes.map(\.name) == ["Scene 1", "Scene 2", "Scene 10"])

        // Order the film, then damage the middle scene and move another one.
        let ids = project.scenes.map(\.id)
        try project.moveScene(ids[2], before: ids[0])
        let plan = project.shotsURL(for: ids[0])
        let good = try Data(contentsOf: plan)
        try Data("{".utf8).write(to: plan)
        project = try ProductionProject.open(at: root)
        #expect(project.scenes.map(\.name) == ["Scene 10", "Scene 2"])
        try project.moveScene(ids[1], before: ids[2])
        try good.write(to: plan)
        #expect(try ProductionProject.open(at: root).scenes.map(\.name) == ["Scene 2", "Scene 10", "Scene 1"])
    }
}
