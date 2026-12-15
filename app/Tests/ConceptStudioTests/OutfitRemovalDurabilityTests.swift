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
        let planBytes: Data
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

        /// What a fresh launch sees: both files read from disk, nothing from memory.
        func freshOpen() throws -> Opened {
            let opened = try ProductionProject.open(at: root)
            let document = try ShotsDocumentFile.load(from: opened.shotsURL(for: scene.id), recoverUnreadable: false)
            let reloaded = try #require(document.document.scenes.first?.shots.first)
            let plan = try opened.plan(sceneID: scene.id, shot: reloaded)
            let planURL = root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)/plan.json")
            return try Opened(slugs: reloaded.referenceAssetSlugs, plan: plan, planBytes: Data(contentsOf: planURL))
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
        let store = try ShotsStore(
            catalog: .bundled(), document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: project.shotsURL(for: scene.id)
        )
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
        #expect(setup.store.historyRestores == 1 && !setup.store.canUndo && setup.store.canRedo)
        let undone = try ProductionProject.open(at: setup.root)
        #expect(try undone.plan(sceneID: setup.scene.id, shot: setup.shot).routes == setup.routes)
        #expect(try undone.plan(sceneID: setup.scene.id, shot: setup.shot).writtenShot == plan.writtenShot)
        #expect(setup.store.currentShot?.referenceAssetSlugs == ["ava", "suit", "room"])

        setup.store.redo()
        #expect(setup.store.historyRestores == 2 && setup.store.canUndo && !setup.store.canRedo)
        try setup.store.flush()
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "room"])
        #expect(reopened.plan.routes == [setup.routes[0], setup.routes[2]])
        #expect(reopened.plan.writtenShot == plan.writtenShot)
        #expect(reopened.plan.outfit(wornBy: "ava") == nil)
    }

    // MARK: Interruption facts (what a fresh open shows today)

    @Test func planSavedButShotsNotWrittenOpensWithTheAssetAndADefaultRoute() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        // The plan is saved inside the edit; the 500 ms debounce has not written shots.json when the process dies.
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "suit", "room"])
        let route = try #require(opened.plan.routes.first { $0.slug == "suit" })
        // Neither the before-state (exact adapter, worn by Ava) nor the after-state (asset gone).
        #expect(route == setup.project.defaultRoute(for: "suit") && route != setup.routes[1])
        #expect(opened.plan.outfit(wornBy: "ava") == nil)
        // The exact selection is nowhere on disk any more.
        #expect(opened.planBytes.range(of: Data("coat.safetensors".utf8)) == nil)
    }

    @Test func shotsWrittenButPlanNotSavedOpensWithoutTheAssetAndTheOldRoute() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: { _ in }
        )
        try setup.store.flush()
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "room"])
        // The route survives, so Ava still wears an asset the shot no longer has.
        #expect(opened.plan.routes == setup.routes && opened.plan.outfit(wornBy: "ava") == "suit")
    }

    @Test func undoInterruptedAfterThePlanOpensWithoutTheAssetAndTheRestoredRoute() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        try setup.store.flush()
        setup.store.undo()
        // The undo has restored the route in plan.json; shots.json still waits for the debounce.
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "room"])
        #expect(opened.plan.routes == setup.routes && opened.plan.outfit(wornBy: "ava") == "suit")
    }
}
