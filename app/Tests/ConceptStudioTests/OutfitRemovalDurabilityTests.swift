import ConceptCore
@testable import ConceptStudio
import Foundation
import Observation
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

        var planURL: URL {
            root.appendingPathComponent("scenes/\(scene.id)/shots/\(shot.id)/plan.json")
        }

        /// Makes the next shots.json write fail (a rename over a non-empty folder) while the file stays writable
        /// to the scene checks. Returns the bytes to put back.
        func blockShotsWrite() throws -> Data {
            let bytes = try Data(contentsOf: shotsURL)
            try FileManager.default.removeItem(at: shotsURL)
            try FileManager.default.createDirectory(at: shotsURL, withIntermediateDirectories: false)
            try Data("x".utf8).write(to: shotsURL.appendingPathComponent("blocker"))
            return bytes
        }

        func unblockShotsWrite(_ bytes: Data) throws {
            try FileManager.default.removeItem(at: shotsURL)
            try bytes.write(to: shotsURL)
        }

        var planFolder: URL {
            planURL.deletingLastPathComponent()
        }

        var isPlanFolderLocked: Bool {
            let mode = try? FileManager.default.attributesOfItem(atPath: planFolder.path)[.posixPermissions] as? Int
            return mode == 0o555
        }

        /// At the moment the store replaces its document (after a history step has restored plan.json, before it
        /// writes shots.json) blocks the shots write and makes plan.json's folder unwritable, so the step fails
        /// and the put-back of the plan fails too. Blocking earlier would stop the step before it writes anything.
        /// Returns the shots.json bytes to put back.
        @MainActor func failBothWritesWhenDocumentChanges() throws -> Data {
            try failWritesWhenDocumentChanges(lockPlan: true)
        }

        /// The same moment, with plan.json left writable: the shots write fails and the plan can be put back.
        @MainActor func failShotsWriteWhenDocumentChanges() throws -> Data {
            try failWritesWhenDocumentChanges(lockPlan: false)
        }

        @MainActor private func failWritesWhenDocumentChanges(lockPlan: Bool) throws -> Data {
            let bytes = try Data(contentsOf: shotsURL)
            let shots = shotsURL
            let folder = planFolder.path
            withObservationTracking {
                _ = store.document
            } onChange: {
                let files = FileManager.default
                try? files.removeItem(at: shots)
                try? files.createDirectory(at: shots, withIntermediateDirectories: false)
                try? Data("x".utf8).write(to: shots.appendingPathComponent("blocker"))
                if lockPlan { try? files.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder) }
            }
            return bytes
        }

        func unlockPlanFolder() {
            try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: planFolder.path)
        }

        /// What a fresh launch sees: both files read from disk, nothing from memory.
        func freshOpen() throws -> Opened {
            let opened = try ProductionProject.open(at: root)
            let document = try ShotsDocumentFile.load(from: opened.shotsURL(for: scene.id), recoverUnreadable: false)
            let reloaded = try #require(document.document.scenes.first?.shots.first)
            let plan = try opened.plan(sceneID: scene.id, shot: reloaded)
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

    // MARK: A failed shots write leaves the step unapplied

    @Test func failedShotsWriteOnRemoveRestoresMemoryAndPlan() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        let documentBefore = setup.store.document
        let shotsBefore = try setup.blockShotsWrite()
        var plan = setup.plan
        #expect(throws: (any Error).self) {
            try plan.removeAssignment(
                "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
            )
        }
        #expect(plan == setup.plan)
        #expect(setup.store.document == documentBefore && !setup.store.canUndo && !setup.store.canRedo)
        #expect(try JSONDecoder().decode(ShotPlan.self, from: Data(contentsOf: setup.planURL)) == setup.plan)
        // The write guards still hold: once the file can be written, the same removal goes through.
        try setup.unblockShotsWrite(shotsBefore)
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "room"] && reopened.plan.routes == [setup.routes[0], setup.routes[2]])
    }

    @Test func failedShotsWriteOnUndoRestoresMemoryAndPlan() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        let planBefore = try JSONDecoder().decode(ShotPlan.self, from: Data(contentsOf: setup.planURL))
        let documentBefore = setup.store.document
        var errors: [String] = []
        setup.store.onError = { errors.append($0) }
        let shotsBefore = try setup.failShotsWriteWhenDocumentChanges()
        setup.store.undo()
        #expect(errors.count == 1)
        #expect(setup.store.document == documentBefore && setup.store.canUndo && !setup.store.canRedo)
        #expect(setup.store.historyRestores == 0)
        #expect(try JSONDecoder().decode(ShotPlan.self, from: Data(contentsOf: setup.planURL)) == planBefore)
        try setup.unblockShotsWrite(shotsBefore)
        setup.store.undo()
        #expect(errors.count == 1 && setup.store.historyRestores == 1 && setup.store.canRedo)
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "suit", "room"] && reopened.plan.routes == setup.routes)
    }

    @Test func failedShotsWriteOnRedoRestoresMemoryAndPlan() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        setup.store.undo()
        let documentBefore = setup.store.document
        var errors: [String] = []
        setup.store.onError = { errors.append($0) }
        let shotsBefore = try setup.failShotsWriteWhenDocumentChanges()
        setup.store.redo()
        #expect(errors.count == 1)
        #expect(setup.store.document == documentBefore && !setup.store.canUndo && setup.store.canRedo)
        #expect(setup.store.historyRestores == 1)
        #expect(try JSONDecoder().decode(ShotPlan.self, from: Data(contentsOf: setup.planURL)).routes == setup.routes)
        try setup.unblockShotsWrite(shotsBefore)
        setup.store.redo()
        #expect(errors.count == 1 && setup.store.historyRestores == 2 && setup.store.canUndo)
        let reopened = try setup.freshOpen()
        #expect(reopened.slugs == ["ava", "room"] && reopened.plan.routes == [setup.routes[0], setup.routes[2]])
    }

    // MARK: Known remaining gap: a crash between the two writes

    /// The plan write succeeds, then the shots write fails and plan.json cannot be put back either (the process
    /// dying at that point leaves the same two files).
    @Test func knownGapRemoveCrashBetweenPlanAndShotsOpensWithDefaultRoute() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        let shotsBefore = try setup.blockShotsWrite()
        var writes = 0
        var failure: (any Error)?
        do {
            try plan.removeAssignment(
                "suit", from: setup.shot, in: setup.store, project: setup.project,
                persist: { changed in
                    writes += 1
                    if writes > 1 { throw StudioError.message("plan.json cannot be written") }
                    try setup.persist(changed)
                }
            )
        } catch { failure = error }
        #expect(failure?.localizedDescription.contains("Review Cast & References") == true)
        #expect(setup.store.document.scenes.first?.shots.first?.referenceAssetSlugs == ["ava", "suit", "room"])
        try setup.unblockShotsWrite(shotsBefore)
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "suit", "room"])
        let route = try #require(opened.plan.routes.first { $0.slug == "suit" })
        // Neither the before-state (exact adapter, worn by Ava) nor the after-state (asset gone).
        #expect(route == setup.project.defaultRoute(for: "suit") && route != setup.routes[1])
        #expect(opened.plan.outfit(wornBy: "ava") == nil)
        #expect(opened.planBytes.range(of: Data("coat.safetensors".utf8)) == nil)
    }

    @Test func knownGapUndoWithShotsAndPlanBothFailingKeepsMemoryAndSurfacesDisagreement() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        let documentBefore = setup.store.document
        var errors: [String] = []
        setup.store.onError = { errors.append($0) }
        let shotsBefore = try setup.failBothWritesWhenDocumentChanges()
        defer { setup.unlockPlanFolder() }
        setup.store.undo()
        // The plan was restored first; only the put-back after the failed shots write could not be written.
        #expect(setup.isPlanFolderLocked, "the step reached the shots write")
        #expect(errors.count == 1 && errors.first?.contains("assets and routing may disagree") == true)
        #expect(setup.store.document == documentBefore && setup.store.canUndo && !setup.store.canRedo)
        #expect(setup.store.historyRestores == 0)
        setup.unlockPlanFolder()
        try setup.unblockShotsWrite(shotsBefore)
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "room"])
        #expect(opened.plan.routes == setup.routes && opened.plan.outfit(wornBy: "ava") == "suit")
    }

    @Test func knownGapRedoWithShotsAndPlanBothFailingKeepsMemoryAndSurfacesDisagreement() throws {
        let setup = try fixture()
        defer { try? FileManager.default.removeItem(at: setup.root) }
        var plan = setup.plan
        try plan.removeAssignment(
            "suit", from: setup.shot, in: setup.store, project: setup.project, persist: setup.persist
        )
        setup.store.undo()
        let documentBefore = setup.store.document
        var errors: [String] = []
        setup.store.onError = { errors.append($0) }
        let shotsBefore = try setup.failBothWritesWhenDocumentChanges()
        defer { setup.unlockPlanFolder() }
        setup.store.redo()
        #expect(setup.isPlanFolderLocked, "the step reached the shots write")
        #expect(errors.count == 1 && errors.first?.contains("assets and routing may disagree") == true)
        #expect(setup.store.document == documentBefore && !setup.store.canUndo && setup.store.canRedo)
        #expect(setup.store.historyRestores == 1)
        setup.unlockPlanFolder()
        try setup.unblockShotsWrite(shotsBefore)
        let opened = try setup.freshOpen()
        #expect(opened.slugs == ["ava", "suit", "room"])
        let route = try #require(opened.plan.routes.first { $0.slug == "suit" })
        #expect(route == setup.project.defaultRoute(for: "suit") && route != setup.routes[1])
        #expect(opened.plan.outfit(wornBy: "ava") == nil)
    }
}
