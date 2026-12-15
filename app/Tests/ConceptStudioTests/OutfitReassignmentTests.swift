import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// An outfit removed on the shot page and added back in Blockout is a new assignment, not the old one.
@MainActor @Suite("Outfit added back after removal")
struct OutfitReassignmentTests {
    private let root = temporaryTestDirectory()
    private let sceneID: SceneID
    private let shotID: ShotID
    private let routes = [
        ShotRoute(slug: "ava", method: .textOnly),
        ShotRoute(
            slug: "suit", method: .adapter, strength: 0.72, runID: "r2", checkpoint: "coat.safetensors", wornBy: "ava"
        ),
    ]
    private let fresh = ShotRoute(slug: "suit")

    init() throws {
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Window")
        for (name, role) in [("Ava", ReferenceAssetRole.character), ("Suit", .outfit)] {
            try project.storeAsset(project.newAsset(name: name, role: role))
        }
        scene.shots[0].referenceAssetSlugs = ["ava", "suit"]
        sceneID = scene.id
        shotID = scene.shots[0].id
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.savePlan(ShotPlan(writtenShot: "Ava waits.", routes: routes), sceneID: scene.id, shotID: shotID)
    }

    /// The scene as a newly launched app opens it.
    private func open() throws -> (project: ProductionProject, store: ShotsStore) {
        let project = try ProductionProject.open(at: root)
        let scene = try #require(project.scenes.first)
        return try (project, project.sceneStore(for: scene))
    }

    /// Both files as they are on disk.
    private func saved() throws -> (slugs: [String], plan: ShotPlan) {
        let project = try ProductionProject.open(at: root)
        let shot = try #require(project.scenes.first?.shots.first)
        return try (shot.referenceAssetSlugs, project.plan(sceneID: sceneID, shot: shot))
    }

    private func removeSuit(_ project: ProductionProject, _ store: ShotsStore) throws {
        let shot = try #require(store.currentShot)
        var plan = try project.plan(sceneID: sceneID, shot: shot, scene: store.currentScene)
        try plan.removeAssignment("suit", from: shot, in: store, project: project) {
            try project.savePlan($0, sceneID: sceneID, shotID: shotID)
        }
    }

    /// What Blockout's Add reference asset menu sends.
    private func addSuitInBlockout(_ store: ShotsStore) throws {
        try store.perform(.setShotReferenceAssets(shotID, ["ava", "suit"]))
    }

    @Test(arguments: [false, true])
    func theOldRouteStaysGone(reopenedBetween: Bool) throws {
        defer { try? FileManager.default.removeItem(at: root) }
        var (project, store) = try open()
        try removeSuit(project, store)
        // Closing here leaves the pair of files that a crash straight after the removal would.
        if reopenedBetween { (project, store) = try open() }
        try addSuitInBlockout(store)
        try store.flush()
        var result = try saved()
        #expect(result.slugs == ["ava", "suit"])
        #expect(result.plan.routes == [routes[0], fresh] && result.plan.writtenShot == "Ava waits.")

        // A deliberate new choice and an unrelated Blockout edit both survive reopening.
        result.plan.assignOutfit("suit", to: "ava", assets: project.assets)
        result.plan.routes[1].strength = 0.5
        try project.savePlan(result.plan, sceneID: sceneID, shotID: shotID)
        (project, store) = try open()
        try store.perform(.renameShot(shotID, name: "Doorway"))
        try store.flush()
        #expect(try saved().plan == result.plan)
    }

    @Test func undoRestoresTheOldRouteAndRedoDoesNot() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, store) = try open()
        try removeSuit(project, store)
        try addSuitInBlockout(store)
        store.undo()
        store.undo()
        try store.flush()
        #expect(try saved().plan.routes == routes)
        store.redo()
        #expect(try saved().plan.routes == [routes[0]])
        store.redo()
        try store.flush()
        let result = try saved()
        #expect(result.slugs == ["ava", "suit"] && result.plan.routes == [routes[0], fresh])
    }

    @Test func anEditWaitsWhenTheOldRouteCannotBeCleared() throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let (project, store) = try open()
        try removeSuit(project, store)
        let before = store.document
        let folder = root.appendingPathComponent("scenes/\(sceneID)/shots/\(shotID)")
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        #expect(throws: (any Error).self) { try addSuitInBlockout(store) }
        #expect(store.document == before)
        #expect(try saved().plan.routes == [routes[0]])

        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try addSuitInBlockout(store)
        try store.flush()
        #expect(try saved().plan.routes == [routes[0], fresh])
    }
}
