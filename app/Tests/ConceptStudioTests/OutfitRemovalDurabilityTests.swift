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

        var planURL: URL {
            root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)/plan.json")
        }

        /// Break only the store's write path. The real scene must remain writable, otherwise
        /// undo and redo stop at requireWritableScene before saving the plan.
        func withShotsWriteBlocked(_ body: () throws -> Void) throws {
            let link = root.appendingPathComponent("scene-link")
            try FileManager.default.removeItem(at: link)
            try Data().write(to: link)
            defer {
                try? FileManager.default.removeItem(at: link)
                try? FileManager.default.createSymbolicLink(
                    at: link,
                    withDestinationURL: shotsURL.deletingLastPathComponent()
                )
            }
            try body()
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
    private func fixture(bound: Bool = true) throws -> Fixture {
        let root = temporaryTestDirectory()
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Window")
        for (name, role) in [("Ava", ReferenceAssetRole.character), ("Suit", .outfit), ("Room", .location)] {
            try project.storeAsset(project.newAsset(name: name, role: role))
        }
        scene.shots[0].referenceAssetSlugs = bound ? ["ava", "suit", "room"] : ["ava", "room"]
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
        let link = root.appendingPathComponent("scene-link")
        let target = project.shotsURL(for: scene.id)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target.deletingLastPathComponent())
        let store = try ShotsStore(
            catalog: .bundled(), document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: link.appendingPathComponent(target.lastPathComponent)
        )
        store.settlePlans = project.settlePlans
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
        // Undo wrote shots.json in the same step: no flush, yet a fresh open already shows the before-state.
        let afterUndo = try setup.freshOpen()
        #expect(afterUndo.slugs == ["ava", "suit", "room"] && afterUndo.plan.routes == setup.routes)

        setup.store.redo()
        #expect(setup.store.historyRestores == 2 && setup.store.canUndo && !setup.store.canRedo)
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "room"])
        #expect(reopened.plan.routes == [setup.routes[0], setup.routes[2]])
        #expect(reopened.plan.writtenShot == plan.writtenShot)
        #expect(reopened.plan.outfit(wornBy: "ava") == nil)
    }

    /// Ava's appearance puts the Suit on, so removing her takes it along and undo brings its exact settings back.
    @Test func undoingACharactersRemovalRestoresTheOutfitTheyLeftWith() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        try setup.store.perform(.setShotReferenceAssets(setup.shot.id, ["ava", "room"]))
        var project = setup.project
        var ava = try #require(project.assets.first { $0.slug == "ava" })
        ava.wears = ["suit"]
        try project.storeAsset(ava)
        let shot = try #require(setup.store.currentShot)
        var plan = try project.plan(sceneID: setup.scene.id, shot: shot)
        #expect(plan.routes == setup.routes)
        try plan.removeAssignment("ava", from: shot, in: setup.store, project: project, persist: setup.persist)
        #expect(plan.routes == [setup.routes[2]])
        setup.store.undo()
        #expect(try setup.freshOpen().plan.routes == setup.routes)
        setup.store.redo()
        #expect(try setup.freshOpen().plan.routes == [setup.routes[2]])
    }

    @Test func aPlanOnlyRouteNeverNeedsASecondWrite() throws {
        let setup = try fixture(bound: false)
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try setup.withShotsWriteBlocked {
            try plan.removeAssignment(
                "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
            )
            #expect(try setup.freshOpen().plan == plan)
            setup.store.undo()
            #expect(try setup.freshOpen().plan == setup.plan)
            setup.store.redo()
            #expect(try setup.freshOpen().plan == plan)
            #expect(setup.store.historyRestores == 2)
        }
    }

    @Test(arguments: ["remove", "undo", "redo"])
    func interruptedEditKeepsTheLastCommittedAssignment(step: String) throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        func remove() throws {
            try plan.removeAssignment(
                "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
            )
        }
        if step != "remove" { try remove() }
        if step == "redo" { setup.store.undo() }
        let before = try setup.freshOpen()
        plan = before.plan
        plan.writtenShot = "Hold on the door."
        try setup.persist(plan)
        let document = setup.store.document
        let restores = setup.store.historyRestores
        let undo = setup.store.canUndo, redo = setup.store.canRedo
        var failures: [String] = []
        setup.store.onError = { failures.append($0) }
        func perform() throws {
            switch step {
            case "remove": try remove()
            case "undo": setup.store.undo()
            default: setup.store.redo()
            }
        }
        try setup.withShotsWriteBlocked {
            if step == "remove" {
                #expect(throws: (any Error).self) { try perform() }
            } else {
                try perform()
                #expect(failures.count == 1)
            }
            // Prove that the first file was replaced. This is the exact on-disk pair a crash would leave.
            let prepared = try JSONDecoder().decode(ShotPlan.self, from: Data(contentsOf: setup.planURL))
            #expect(prepared.routeIfAssigned == "suit" && prepared.routes == setup.routes)
            #expect(setup.store.document == document && setup.store.historyRestores == restores)
            #expect(setup.store.canUndo == undo && setup.store.canRedo == redo)
            let opened = try setup.freshOpen()
            #expect(opened.slugs == before.slugs && opened.plan == plan)
        }
        failures.removeAll()
        try perform()
        #expect(failures.isEmpty)
        let after = try setup.freshOpen()
        let restored = step == "undo"
        #expect(after.slugs == (restored ? ["ava", "suit", "room"] : ["ava", "room"]))
        #expect(after.plan.routes == (restored ? setup.routes : [setup.routes[0], setup.routes[2]]))
        #expect(after.plan.writtenShot == "Hold on the door.")
    }
}
