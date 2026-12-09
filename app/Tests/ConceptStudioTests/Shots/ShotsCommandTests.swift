@testable import ConceptStudio
import PrevisCore
import Testing

@Suite("Shots document commands")
@MainActor
struct ShotsCommandTests {
    @Test func duplicateShotSharesBlockingAndRenewsOnlyCameraIdentifiers() throws {
        let store = try sampleStore()
        let scene = try #require(store.currentScene)
        let original = try #require(store.currentShot)
        try store.perform(.duplicateShot(original.id, newID: "shot_copy"))
        let copy = try #require(store.currentScene?.shots.last)
        #expect(copy.id == "shot_copy")
        #expect(copy.blockingTakeID == original.blockingTakeID)
        #expect(store.currentScene?.blocking == scene.blocking)
        #expect(Set(copy.camera.marks.map(\.id)).isDisjoint(with: original.camera.marks.map(\.id)))
        var normalized = copy
        normalized.id = original.id
        normalized.camera.marks = zip(copy.camera.marks, original.camera.marks).map { copied, source in
            var mark = copied
            mark.id = source.id
            return mark
        }
        #expect(normalized == original)
        store.undo()
        #expect(store.currentScene == scene)
    }

    @Test func duplicateCommandProducesTheSameDocumentFromTheSameInput() throws {
        let catalog = try ContentCatalog.bundled()
        let original = ShotsSamples.twoPersonWalk()
        let shotID = try #require(original.scenes.first?.shots.first?.id)
        var first = original
        var second = original
        let command = ShotsCommand.duplicateShot(shotID, newID: "deterministic_copy")
        try ShotsCommandApplication.apply(command, to: &first, catalog: catalog)
        try ShotsCommandApplication.apply(command, to: &second, catalog: catalog)
        #expect(first == second)
    }

    @Test func importingAnyConflictingIdentifierIsAtomic() throws {
        let store = try sampleStore()
        let original = store.document
        var scene = try #require(store.currentScene)
        scene.id = "new_scene"
        #expect(throws: ShotsEditingError.self) { try store.perform(.importScenes([scene])) }
        #expect(store.document == original)
        #expect(!store.canUndo)
        let empty = ShotsStore(catalog: store.catalog, document: ShotsDocument(version: 1), saveURL: nil)
        var conflict = scene
        conflict.id = "another_scene"
        #expect(throws: ShotsEditingError.self) { try empty.perform(.importScenes([scene, conflict])) }
        #expect(empty.document.scenes.isEmpty)
        try empty.perform(.importScenes([scene]))
        #expect(empty.currentSceneID == scene.id)
        #expect(empty.currentShotID == scene.shots.first?.id)
    }

    @Test func cameraCommandsAndMarkDeletionAreUndoable() throws {
        let store = try sampleStore()
        let shot = try #require(store.currentShot)
        let entity = try #require(store.currentScene?.entities.first)
        try store.perform(.setCameraRig(shot.id, sensor: .fullFrame, rig: .handheld, intensity: 0.5))
        try store.perform(.setTracking(shot.id, [entity.id]))
        try store.perform(.setMount(shot.id, entity.id))
        #expect(store.currentShot?.camera.sensor == .fullFrame)
        #expect(store.currentShot?.camera.rig == .handheld)
        #expect(store.currentShot?.camera.rigIntensity == 0.5)
        #expect(store.currentShot?.camera.trackIDs == [entity.id])
        #expect(store.currentShot?.camera.mountID == entity.id)
        let mark = try #require(shot.camera.marks.first)
        store.selection = .cameraMark(mark.id)
        let before = store.document
        try store.perform(.deleteMarks(shot.id, [mark.id]))
        #expect(store.currentShot?.camera.marks.contains { $0.id == mark.id } == false)
        #expect(store.selection == .none)
        store.undo()
        #expect(store.document == before)
    }

    @Test func deletingAnEntityCleansReferencesAndUndoRestoresThem() throws {
        var document = ShotsSamples.twoPersonWalk()
        let parent = document.scenes[0].entities[0].id
        let child = document.scenes[0].entities[1].id
        document.scenes[0].entities[1].attachment = EntityAttachment(
            parentID: parent, offset: .zero, rotation: .yaw(0)
        )
        document.scenes[0].blocking[0].tracks[1].marks[0].boardID = parent
        document.scenes[0].shots[0].camera.mountID = parent
        document.scenes[0].shots[0].camera.trackIDs = [parent, child]
        document.scenes[0].shots[0].notes.characters = [
            CharacterNote(entityID: parent, appearance: "Parent"),
            CharacterNote(entityID: child, appearance: "Child"),
        ]
        let store = try ShotsStore(catalog: ContentCatalog.bundled(), document: document, saveURL: nil)
        store.selection = .entities([parent, child])
        try store.perform(.deleteEntities([parent]))
        let scene = try #require(store.currentScene)
        #expect(!scene.entities.contains { $0.id == parent })
        #expect(scene.entities.first { $0.id == child }?.attachment == nil)
        #expect(!scene.blocking[0].tracks.contains { $0.entityID == parent })
        #expect(scene.blocking[0].tracks.flatMap(\.marks).allSatisfy { $0.boardID != parent })
        #expect(scene.shots[0].camera.mountID == nil)
        #expect(scene.shots[0].camera.trackIDs == [child])
        #expect(scene.shots[0].notes.characters.map(\.entityID) == [child])
        #expect(store.selection == .entities([child]))
        store.undo()
        #expect(store.document == document)
    }

    @Test func rejectedGeneratedEditsPreserveTheCommittedDocumentAndHistory() throws {
        let store = try sampleStore()
        let shot = try #require(store.currentShot)
        let actor = try #require(store.currentScene?.entities.first)
        let original = store.document
        let commands: [ShotsCommand] = [
            .applyMotion(shot.id, actor.id, motionID: "missing_motion", atFrame: 24),
            .overlayMotion(shot.id, actor.id, motionID: "missing_motion"),
            .applyActionPath(shot.id, actor.id, pathID: "missing_path", atFrame: 24, duration: 1, speed: nil),
            .applyCameraMove(shot.id, moveID: "missing_move", subjects: [actor.id]),
            .attach(child: "missing_actor", parent: actor.id, shot: shot.id, atFrame: 24),
            .setAttachmentHand(actor.id, .left, shot: shot.id),
            .stageFight(shot.id, .swordExchange, actors: [actor.id, actor.id], first: 2, last: 26),
        ]
        for command in commands {
            #expect(throws: (any Error).self) { try store.perform(command) }
            #expect(store.document == original)
            #expect(!store.canUndo)
            #expect(!store.canRedo)
        }
    }

    @Test func assigningAHandSnapsThePropAndUndoRestoresTheAttachment() throws {
        let store = try sampleStore()
        let scene = try #require(store.currentScene)
        let shot = try #require(store.currentShot)
        let actor = try #require(scene.entities.first)
        let prop = PrevisEntity(
            id: "blade", assetID: "prop.sword", name: "Sword",
            placement: Placement(position: Vec3(0, 0, 2), heading: 0.5, scale: 1)
        )
        try store.perform(.addEntity(scene.id, prop))
        try store.perform(.attach(child: prop.id, parent: actor.id, shot: shot.id, atFrame: 12))
        let body = store.document
        for hand in [AttachmentHand.left, .right] {
            try store.perform(.setAttachmentHand(prop.id, hand, shot: shot.id))
            let link = try #require(store.currentScene?.entities.first { $0.id == prop.id }?.attachment)
            #expect(link == EntityAttachment(parentID: actor.id, offset: .zero, rotation: .identity, hand: hand))
            store.undo()
            #expect(store.document == body)
        }
    }

    @Test func stagedMarksAreEditableAndThePairUndoesTogetherInTheChosenTake() throws {
        let store = try sampleStore()
        let scene = try #require(store.currentScene)
        let originalShot = try #require(store.currentShot)
        let actors = scene.entities.filter { FightBlocking.canStage($0, catalog: store.catalog) }.map(\.id)
        try store.perform(.duplicateShot(originalShot.id, newID: "exchange"))
        try store.perform(.giveOwnBlocking("exchange", takeID: "exchange-take"))
        let before = store.document
        try store.perform(.stageFight("exchange", .swordExchange, actors: actors, first: 2, last: 26))
        let staged = store.document
        let takes = staged.scenes[0].blocking
        #expect(takes.first { $0.id == originalShot.blockingTakeID } == before.scenes[0].blocking.first)
        let editedTake = try #require(takes.first { $0.id == "exchange-take" })
        let tracks = editedTake.tracks.filter { actors.contains($0.entityID) }
        let cue = FrameGrid.time(ofFrame: 14)
        #expect(tracks.count == 2 && tracks.allSatisfy { $0.marks.contains { $0.time == cue } })
        var mark = try #require(tracks.first?.marks.first { $0.time == cue })
        mark.hold = 0.125
        try store.perform(.updateActorMark("exchange", actors[0], mark))
        #expect(store.currentScene?.blocking.first { $0.id == "exchange-take" }?.tracks.first?.marks
            .contains(mark) == true)
        store.undo()
        #expect(store.document == staged)
        store.undo()
        #expect(store.document == before)
        store.redo()
        #expect(store.document == staged)
    }

    @Test func reorderingAndTrimmingUseSceneOrderAndKeepTheGeneratedFrames() throws {
        let store = try sampleStore()
        let first = try #require(store.currentShot)
        let second = try store.copyShot(first.id)
        try store.perform(.setEditFrameCount(second, 1))
        let trimmed = try #require(store.currentScene)
        try store.perform(.moveShot(second, by: -1))

        let scene = try #require(store.currentScene)
        let list = try PrevisCutList(scene: scene)
        #expect(store.currentShotID == second)
        #expect(scene.shots.map(\.id) == [second, first.id])
        #expect(scene.shots.map(\.frameCount) == [first.frameCount, first.frameCount])
        #expect(list.frameCount == 1 + first.frameCount)
        #expect(list.cut(at: -1) == nil)
        #expect(list.cut(at: 0)?.shotID == second)
        #expect(list.cut(at: 1)?.shotID == first.id)
        #expect(list.cut(at: first.frameCount)?.shotID == first.id)
        #expect(list.cut(at: list.frameCount) == nil)
        #expect(throws: ShotsEditingError.self) { try store.perform(.moveShot(second, by: -1)) }
        store.undo()
        #expect(store.currentScene == trimmed)
        store.redo()
        #expect(store.currentScene == scene)
    }

    @Test func shorteningGeneratedFramesOnlyClearsATrimWhenItReachesTheNewLength() throws {
        let store = try sampleStore()
        let shot = try #require(store.currentShot)
        try store.perform(.setEditFrameCount(shot.id, 30))
        try store.perform(.setFrameCount(shot.id, 39))
        #expect(store.currentShot?.editFrameCount == 30)
        try store.perform(.setFrameCount(shot.id, 22))
        #expect(store.currentShot?.editFrameCount == nil)
        try store.perform(.setFrameCount(shot.id, 39))
        #expect(store.currentShot?.editFrames == 39)
        try store.perform(.setEditFrameCount(shot.id, 7))
        try store.perform(.setEditFrameCount(shot.id, 39))
        #expect(store.currentShot?.editFrameCount == nil)
    }

    @Test func invalidTrimLeavesTheDocumentAndUndoHistoryIntact() throws {
        let store = try sampleStore()
        let shot = try #require(store.currentShot)
        let original = store.document
        for length in [0, shot.frameCount + 1] {
            #expect(throws: ShotsError.self) { try store.perform(.setEditFrameCount(shot.id, length)) }
            #expect(store.document == original)
            #expect(!store.canUndo)
        }
    }

    private func sampleStore() throws -> ShotsStore {
        try ShotsStore(catalog: ContentCatalog.bundled(), document: ShotsSamples.twoPersonWalk(), saveURL: nil)
    }
}
