import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Removing an outfit changes two files: plan.json (the route) and shots.json (the shot's asset list).
@MainActor @Suite("Outfit removal across plan.json and shots.json")
struct OutfitRemovalDurabilityTests {
    private struct Opened {
        let slugs: [String]
        let plan: ShotPlan
    }

    private struct Fixture {
        let root: URL
        let project: ProductionProject
        let scene: PrevisScene
        let shot: Shot
        let store: ShotsStore
        let routes: [ShotRoute]
        let plan: ShotPlan

        var shotsURL: URL {
            project.shotsURL(for: scene.id)
        }

        func persist(_ plan: ShotPlan) throws {
            try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        }

        var planFolder: URL {
            root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)")
        }

        func allowPlanWrites(_ allowed: Bool) throws {
            try FileManager.default.setAttributes(
                [.posixPermissions: allowed ? 0o755 : 0o555], ofItemAtPath: planFolder.path
            )
        }

        /// What a fresh launch sees: both files read from disk, nothing from memory.
        func freshOpen() throws -> Opened {
            let opened = try ProductionProject.open(at: root)
            let document = try ShotsDocumentFile.load(from: opened.shotsURL(for: scene.id), recoverUnreadable: false)
            let reloaded = try #require(document.document.scenes.first?.shots.first)
            let plan = try opened.plan(sceneID: scene.id, shot: reloaded)
            return Opened(slugs: reloaded.referenceAssetSlugs, plan: plan)
        }
    }

    /// Ava wears the Suit through an exact adapter selection, which a default route could never reproduce.
    private func fixture() throws -> Fixture {
        let root = temporaryTestDirectory()
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Window")
        for (name, role) in [("Ava", ReferenceAssetRole.character), ("Suit", .outfit), ("Room", .location)] {
            try project.storeAsset(project.newAsset(name: name, role: role))
        }
        scene.shots[0].referenceAssetSlugs = ["ava", "suit", "room"]
        let shot = scene.shots[0]
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        let routes = [
            ShotRoute(slug: "ava", method: .adapter, runID: "r1", checkpoint: "ava.safetensors"),
            ShotRoute(
                slug: "suit", method: .adapter, strength: 0.72, runID: "r2", checkpoint: "coat.safetensors",
                wornBy: "ava"
            ),
            ShotRoute(slug: "room", method: .textOnly),
        ]
        var plan = ShotPlan(routes: routes)
        plan.writtenShot = "Ava steps into the light."
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let store = try project.sceneStore(for: scene)
        return Fixture(root: root, project: project, scene: scene, shot: shot, store: store, routes: routes, plan: plan)
    }

    @Test func undoAndRedoKeepLaterPlanEditsAndSurviveReopening() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        #expect(plan.routes == [setup.routes[0], setup.routes[2]] && setup.store.canUndo)
        // An unrelated setting changes and is saved after the removal.
        plan.writtenShot = "Ava leaves through the door."
        try setup.persist(plan)

        setup.store.undo()
        #expect(setup.store.canRedo)
        let undone = try ProductionProject.open(at: setup.root)
        #expect(try undone.plan(sceneID: setup.scene.id, shot: setup.shot).routes == setup.routes)
        #expect(try undone.plan(sceneID: setup.scene.id, shot: setup.shot).writtenShot == plan.writtenShot)
        #expect(setup.store.currentShot?.referenceAssetSlugs == ["ava", "suit", "room"])
        // Undo wrote shots.json in the same step: no flush, yet a fresh open already shows the before-state.
        let afterUndo = try setup.freshOpen()
        #expect(afterUndo.slugs == ["ava", "suit", "room"] && afterUndo.plan.routes == setup.routes)

        setup.store.redo()
        #expect(setup.store.canUndo && !setup.store.canRedo)
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "room"])
        #expect(reopened.plan.routes == [setup.routes[0], setup.routes[2]])
        #expect(reopened.plan.writtenShot == plan.writtenShot)
        #expect(reopened.plan.outfit(wornBy: "ava") == nil)
    }

    @Test(arguments: ["remove", "undo"])
    func aFailedWriteLeavesBothFilesAndUndoAsTheyWere(step: String) throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        func change() throws {
            if step == "undo" { setup.store.undo() } else {
                try plan.removeAssignment(
                    "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
                )
            }
        }
        if step == "undo" {
            try plan.removeAssignment(
                "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
            )
        }
        let before = try setup.freshOpen(), undoable = setup.store.canUndo
        var failures = 0
        setup.store.onError = { _ in failures += 1 }
        try setup.allowPlanWrites(false)
        do { try change() } catch { failures += 1 }
        try setup.allowPlanWrites(true)
        #expect(failures == 1)
        let after = try setup.freshOpen()
        #expect(after.slugs == before.slugs && after.plan == before.plan)
        #expect(setup.store.currentShot?.referenceAssetSlugs == before.slugs && setup.store.canUndo == undoable)

        try change()
        #expect(try setup.freshOpen().slugs == (step == "undo" ? ["ava", "suit", "room"] : ["ava", "room"]))
    }

    /// 1.3 wrote the plan first, with a marker, and let shots.json decide. It can have stopped between the two.
    @Test(arguments: [true, false])
    func anEdit13LeftHalfDoneIsFinishedWhenTheSceneOpens(listed: Bool) throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var left = setup.plan
        left.routeIfAssigned = "suit"
        try setup.persist(left)
        if !listed {
            var scene = setup.scene
            scene.shots[0].referenceAssetSlugs = ["ava", "room"]
            try ShotsDocumentFile.save(
                ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: setup.shotsURL
            )
        }
        let store = try setup.project.sceneStore(for: setup.scene)
        // Listing it again gives it a fresh route, never the old one back.
        try store.perform(.setShotReferenceAssets(setup.shot.id, ["ava", "suit", "room"]))
        let suit = try setup.freshOpen().plan.routes.first { $0.slug == "suit" }
        #expect((suit == setup.routes[1]) == listed)
    }
}
