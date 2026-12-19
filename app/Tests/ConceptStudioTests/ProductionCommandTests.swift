import AVFoundation
@testable import ConceptStudio
import Foundation
import Testing

@MainActor struct ProductionCommandTests {
    @Test func commandNeverFollowsAGrantForAnotherFolder() throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let requested = root.appendingPathComponent("Night").standardizedFileURL
        let different = root.appendingPathComponent("Dawn").standardizedFileURL
        for folder in [requested, different] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let recents = RecentProjects(preferences: prefs.defaults)
        try recents.remember(different)
        let bookmark = try #require(recents.entries.first?.bookmark)
        let stale = RecentProjects.Entry(path: requested.path, bookmark: bookmark)
        let bytes = try JSONEncoder().encode([stale])
        prefs.defaults.set(bytes, forKey: RecentProjects.key)
        #expect(ProductionCommand.projectURL(requested, recents: recents).path == requested.path)
        #expect(prefs.defaults.data(forKey: RecentProjects.key) == bytes)
    }

    @Test func inspectAndExportUseTheSavedTakeTwiceWithoutChangingTheProject() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let folder = root.appendingPathComponent("A production")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        var project = try ProductionProject.create(at: folder)
        let scene = try project.createScene(named: "Opening")
        let shot = try #require(scene.shots.first)
        var selected = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: shot.id, frames: 9
        )
        selected.cost.gpuCost = 0.125
        selected.cost.serverlessExecutionMS = 120_000
        selected.cost.serverlessDelayMS = 11000
        selected.cost.basis = "Execution only"
        selected.execution.renderEndpoint = .init(endpointID: "private-id", templateID: "test", image: "test")
        try project.saveTake(selected, sceneID: scene.id)
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: selected.id)
        try project.commitChoice(choice)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        let before = try project.edit(for: scene.id)
        let placements = [
            SceneEdit.Placement(placementID: UUID(), shotID: shot.id, inFrame: 2, outFrameExclusive: 6),
            SceneEdit.Placement(placementID: UUID(), shotID: shot.id, inFrame: 1, outFrameExclusive: 3),
        ]
        try project.updatePlacements(for: scene.id, edit: before, placements: placements)
        let saved = try Data(contentsOf: project.editURL(for: scene.id))
        let inspect = try await ProductionCommand.run(["inspect", folder.path])
        #expect(inspect.contains(selected.id.uuidString))
        #expect(!inspect.contains(root.path))
        let data = try #require(try JSONSerialization.jsonObject(with: Data(inspect.utf8)) as? [String: Any])
        let scenes = try #require(data["scenes"] as? [[String: Any]])
        let shots = try #require(scenes.first?["shots"] as? [[String: Any]])
        let takes = try #require(shots.first?["takes"] as? [[String: Any]])
        #expect(takes.count == 1 && takes.first?["id"] as? String == selected.id.uuidString)
        #expect(takes.first?["estimatedCost"] as? Double == selected.cost.gpuCost)
        #expect(takes.first?["serverlessExecutionMS"] as? Int == 120_000)
        #expect(takes.first?["serverlessDelayMS"] as? Int == 11000)
        #expect(!inspect.contains("private-id"))
        let cut = try #require(scenes.first?["placements"] as? [[String: Any]])
        #expect(cut.compactMap { $0["inFrame"] as? Int } == [2, 1])
        #expect(cut.compactMap { $0["outFrameExclusive"] as? Int } == [6, 3])
        let path = try await ProductionCommand.run(["export", folder.path, "--scene", scene.id, "--out", root.path])
        let asset = AVURLAsset(url: URL(fileURLWithPath: path))
        let track = try #require(try await asset.loadTracks(withMediaType: .video).first)
        #expect(try await track.load(.timeRange).duration == TakeReviewTiming.shotTime(6))
        #expect(try Data(contentsOf: project.editURL(for: scene.id)) == saved)
        #expect(try ProductionProject.open(at: folder).edit(for: scene.id).placements == placements)
    }

    @Test func anUnchosenShotCanBeInspectedButNotExported() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "No selection")
        try project.addToScene(shotID: #require(scene.shots.first?.id), sceneID: scene.id)
        let inspect = try await ProductionCommand.run(["inspect", root.path])
        #expect(inspect.contains("\"issue\""))
        let args = ["export", root.path, "--scene", scene.id, "--out", root.path]
        await #expect(throws: (any Error).self) { _ = try await ProductionCommand.run(args) }
        await #expect(throws: StudioError.self) { _ = try await ProductionCommand.run(args + ["--replace"]) }
        #expect(try !FileManager.default.contentsOfDirectory(atPath: root.path).contains { $0.hasSuffix(".mov") })
    }
}
