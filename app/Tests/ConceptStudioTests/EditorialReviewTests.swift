import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// Shared repeated-take fixture helper matching section 9 of the CLI/UI contract.
@MainActor
struct RepeatedTakeReviewFixture {
    let root: URL
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let take1: TakeRecord
    let take2: TakeRecord
    let p1: UUID
    let p2: UUID

    static func make() async throws -> Self {
        let root = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = try ProductionProject.create(at: root, name: "Repeated take project")
        let scene = try project.createScene(named: "Repeated take")
        let shot = try #require(scene.shots.first)

        var t1 = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        t1.runName = "T1 wide"
        try project.saveTake(t1, sceneID: scene.id)

        var t2 = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        t2.runName = "T2 alternate"
        try project.saveTake(t2, sceneID: scene.id)

        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: t1.id)
        try project.commitChoice(choice)

        let before = try project.edit(for: scene.id)
        let p1 = UUID()
        let p2 = UUID()
        let placements = [
            SceneEdit.Placement(placementID: p1, shotID: shot.id, inFrame: 2, outFrameExclusive: 6),
            SceneEdit.Placement(placementID: p2, shotID: shot.id, inFrame: 1, outFrameExclusive: 3),
        ]
        try project.updatePlacements(for: scene.id, edit: before, placements: placements)
        return Self(root: root, project: project, scene: scene, shot: shot, take1: t1, take2: t2, p1: p1, p2: p2)
    }
}

@MainActor
@Suite("Editorial review player", .serialized)
struct EditorialReviewTests {
    @Test func repeatedTakeFixtureMatchesContractPointsOneTwoAndThree() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }

        let t1URL = try f.project.reviewMovieURL(
            #require(f.take1.completedMovie), sceneID: f.scene.id, shotID: f.shot.id, takeID: f.take1.id
        )
        let t2URL = try f.project.reviewMovieURL(
            #require(f.take2.completedMovie), sceneID: f.scene.id, shotID: f.shot.id, takeID: f.take2.id
        )
        let t1DigestBefore = try RunArtifacts.sha256(of: t1URL)
        let t2DigestBefore = try RunArtifacts.sha256(of: t2URL)
        let savedCutBefore = try Data(contentsOf: f.project.editURL(for: f.scene.id))

        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 1)
        defer { engine.tearDown() }

        assertPointOne(engine, fixture: f)

        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        try await verifyPlaybackAndUnusedTake(engine, note2: note2, fixture: f, savedCutBefore: savedCutBefore)

        // Add reversible trim audition P2 -> [0, 3), audition without touching scene.json, then accept.
        let trimAlt = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Open P2 to frame 0", placementID: f.p2, inFrame: 0, outFrameExclusive: 3
        ))
        var updatedSession = engine.session
        let note2Idx = try #require(updatedSession.notes.firstIndex(where: { $0.id == note2.id }))
        updatedSession.notes[note2Idx].alternatives.append(trimAlt)
        try await engine.replaceSession(updatedSession)

        await engine.selectAlternative(trimAlt.id, in: note2.id)
        #expect(engine.activeTrimAudition?.inFrame == 0 && engine.activeTrimAudition?.outFrameExclusive == 3)
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == savedCutBefore)

        try await engine.accept(alternativeID: trimAlt.id, in: note2.id)
        #expect(engine.totalCutFrames == 7 && !engine.drift.isStale)
        #expect(engine.cutRows[0].inFrame == 2 && engine.cutRows[0].outFrameExclusive == 6)
        #expect(engine.cutRows[0].timelineStartFrame == 0 && engine.cutRows[0].timelineEndFrameExclusive == 4)
        #expect(engine.cutRows[1].inFrame == 0 && engine.cutRows[1].outFrameExclusive == 3)
        #expect(engine.cutRows[1].timelineStartFrame == 4 && engine.cutRows[1].timelineEndFrameExclusive == 7)

        let reopenedProject = try ProductionProject.open(at: f.root)
        let reopenedScene = try #require(reopenedProject.scenes.first(where: { $0.id == f.scene.id }))
        let reopenedEngine = try await EditorialReviewEngine.open(project: reopenedProject, scene: reopenedScene)
        defer { reopenedEngine.tearDown() }

        #expect(reopenedEngine.revision == engine.revision)
        #expect(reopenedEngine.totalCutFrames == 7 && reopenedEngine.cutRows == engine.cutRows)
        #expect(try RunArtifacts.sha256(of: t1URL) == t1DigestBefore)
        #expect(try RunArtifacts.sha256(of: t2URL) == t2DigestBefore)
    }

    private func assertPointOne(_ engine: EditorialReviewEngine, fixture f: RepeatedTakeReviewFixture) {
        #expect(engine.revision.count == 64 && !engine.drift.isStale && engine.totalCutFrames == 6)
        #expect(engine.cutRows.count == 2)
        #expect(engine.cutRows[0].placementID == f.p1 && engine.cutRows[0].takeID == f.take1.id.uuidString)
        #expect(engine.cutRows[0].inFrame == 2 && engine.cutRows[0].outFrameExclusive == 6)
        #expect(engine.cutRows[0].sourceFrameCount == 9)
        #expect(engine.cutRows[0].timelineStartFrame == 0 && engine.cutRows[0].timelineEndFrameExclusive == 4)
        #expect(engine.cutRows[1].placementID == f.p2 && engine.cutRows[1].takeID == f.take1.id.uuidString)
        #expect(engine.cutRows[1].inFrame == 1 && engine.cutRows[1].outFrameExclusive == 3)
        #expect(engine.cutRows[1].sourceFrameCount == 9)
        #expect(engine.cutRows[1].timelineStartFrame == 4 && engine.cutRows[1].timelineEndFrameExclusive == 6)
    }

    private func verifyPlaybackAndUnusedTake(
        _ engine: EditorialReviewEngine,
        note2: EditorialReviewNote,
        fixture f: RepeatedTakeReviewFixture,
        savedCutBefore: Data
    ) async throws {
        await engine.selectNote(note2.id)
        #expect(engine.activeWindow == 3 ..< 6 && engine.currentFrame == 3)

        engine.toggleHalfSpeed()
        #expect(engine.halfSpeed && engine.playbackRate == 0.5)
        engine.toggleLooping()
        #expect(engine.looping)

        engine.play()
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(6))
        #expect(engine.playing && engine.currentFrame == 3)

        engine.toggleLooping()
        engine.handlePlaybackTime(TakeReviewTiming.shotTime(6))
        #expect(!engine.playing && engine.currentFrame == 5)

        let unusedAlt = try #require(note2.alternatives.first {
            if case let .unusedTake(value) = $0 { return value.takeID == f.take2.id }
            return false
        })
        await engine.selectAlternative(unusedAlt.id, in: note2.id)
        #expect(engine.activeAlternativeTakeID == f.take2.id && engine.activeWindow == 1 ..< 3)
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == savedCutBefore)
    }

    @Test func exactRevisionHashMatchesSharedCLICutContract() throws {
        let shotID = "A9EB026D-2856-421D-96F2-18FD162C6A82"
        let take1ID = "187F2412-624A-4E2E-9A0E-6551200182ED"
        let p1 = try #require(UUID(uuidString: "430CCECF-8F80-40C8-A807-3F56FFFA6EEC"))
        let p2 = try #require(UUID(uuidString: "A493BA6C-3809-4865-8CB9-47233DBEC513"))

        var edit = SceneEdit()
        edit.chosenTakeByShot[shotID] = take1ID
        edit.placements = [
            SceneEdit.Placement(placementID: p1, shotID: shotID, inFrame: 2, outFrameExclusive: 6),
            SceneEdit.Placement(placementID: p2, shotID: shotID, inFrame: 1, outFrameExclusive: 3),
        ]
        #expect(try EditorialReviewRevision.digest(of: edit) ==
            "abe75099ec173dc0266c356d051f11e64a0916ee0851a511c1a125dd8d7c7ced")

        try edit.trim(p2, first: 0, last: 2, frameCount: 9)
        #expect(try EditorialReviewRevision.digest(of: edit) ==
            "10dddd51754ae69d0049c4c9ed8dbcf7140b7b55444fd4fab9a3ffbcfde593ba")
    }

    @Test func reviewSessionSurvivesPortableFolderMoveAndReadScene() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        let moved = temporaryTestDirectory("moved-review")
        defer {
            try? FileManager.default.removeItem(at: f.root)
            try? FileManager.default.removeItem(at: moved)
        }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        try await engine.replaceSession(engine.session)
        engine.tearDown()

        try FileManager.default.moveItem(at: f.root, to: moved)
        let reopened = try ProductionProject.open(at: moved)
        #expect(reopened.brokenScenes.isEmpty)
        let scene = try #require(reopened.scenes.first(where: { $0.id == f.scene.id }))
        let review = try reopened.editorialReview(for: scene.id)
        #expect(review?.notes.count == 2)
        #expect(review?.baseline.revision == engine.revision)
    }

    @Test func takeReviewClockSupportsHalfSpeedAndLoopingWindow() async throws {
        let root = temporaryTestDirectory()
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let movie = root.appendingPathComponent("Numbered.mov")
        try ProductionMovieFixture.copyNumbered(first: 0, frames: 9, to: movie)
        let timing = try #require(try await TakeReviewTiming(
            shotStart: .zero, timeline: MediaEditor.videoTimeline(url: movie)
        ))
        let reel = TakeReviewClock.Reel(id: UUID(), url: movie, timing: timing)
        let clock = TakeReviewClock()
        clock.configure([reel], plannedFrames: 9)
        defer { clock.pause() }

        #expect(!clock.halfSpeed && clock.playbackRate == 1.0 && !clock.looping)
        #expect(clock.loopWindow == 0 ..< 9)

        clock.toggleHalfSpeed()
        #expect(clock.halfSpeed && clock.playbackRate == 0.5)

        clock.markIn(at: 2)
        clock.markOut(at: 5)
        #expect(clock.loopWindow == 2 ..< 6)

        clock.toggleLooping()
        #expect(clock.looping)
    }

    @Test func crossCheckSharedDiskFixtureIfConfigured() async throws {
        guard let dir = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_CREW_FIXTURE"], !dir.isEmpty else {
            return
        }
        let fixtureRoot = URL(fileURLWithPath: dir, isDirectory: true)
        let sourceProject = fixtureRoot.appendingPathComponent("Repeated take", isDirectory: true)
        let copyDir = temporaryTestDirectory("crew-repeated-take")
        defer { try? FileManager.default.removeItem(at: copyDir) }
        try FileManager.default.copyItem(at: sourceProject, to: copyDir)

        let inspect1 = try parseJSON(at: fixtureRoot.appendingPathComponent("inspect-1.json"))
        let trim2 = try parseJSON(at: fixtureRoot.appendingPathComponent("trim-2.json"))
        let inspect3 = try parseJSON(at: fixtureRoot.appendingPathComponent("inspect-3.json"))

        let project = try ProductionProject.open(at: copyDir)
        let scene = try #require(project.scenes.first)
        let engine = try await EditorialReviewEngine.open(project: project, scene: scene, contextFrames: 1)
        defer { engine.tearDown() }

        let scene1 = try #require((inspect1["scenes"] as? [[String: Any]])?.first)
        try assertEngineMatchesCLI(engine, cliScene: scene1)

        let p2ID = try #require(UUID(uuidString: "A493BA6C-3809-4865-8CB9-47233DBEC513"))
        let note2 = try #require(engine.session.notes.first(where: { $0.placementID == p2ID }))
        let trimAlt = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Trim P2 to [0, 3)", placementID: p2ID, inFrame: 0, outFrameExclusive: 3
        ))
        var updated = engine.session
        let idx = try #require(updated.notes.firstIndex(where: { $0.id == note2.id }))
        updated.notes[idx].alternatives.append(trimAlt)
        try await engine.replaceSession(updated)
        try await engine.accept(alternativeID: trimAlt.id, in: note2.id)

        let scene2 = try #require(trim2["scene"] as? [String: Any])
        try assertEngineMatchesCLI(engine, cliScene: scene2)

        let reopenedProject = try ProductionProject.open(at: copyDir)
        let reopenedScene = try #require(reopenedProject.scenes.first(where: { $0.id == scene.id }))
        let reopenedEngine = try await EditorialReviewEngine.open(project: reopenedProject, scene: reopenedScene)
        defer { reopenedEngine.tearDown() }

        let scene3 = try #require((inspect3["scenes"] as? [[String: Any]])?.first)
        try assertEngineMatchesCLI(reopenedEngine, cliScene: scene3)

        let exportAsset = AVURLAsset(url: fixtureRoot.appendingPathComponent("export-3.mp4"))
        let exportDuration = try await exportAsset.load(.duration)
        #expect(exportDuration == TakeReviewTiming.shotTime(reopenedEngine.totalCutFrames))
    }

    private func parseJSON(at url: URL) throws -> [String: Any] {
        try #require(JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
    }

    private func assertEngineMatchesCLI(_ engine: EditorialReviewEngine, cliScene: [String: Any]) throws {
        #expect(engine.revision == cliScene["revision"] as? String)
        #expect(engine.totalCutFrames == cliScene["durationFrames"] as? Int)
        let cliPlacements = try #require(cliScene["placements"] as? [[String: Any]])
        #expect(engine.cutRows.count == cliPlacements.count)
        for (row, cli) in zip(engine.cutRows, cliPlacements) {
            #expect(row.placementID.uuidString == cli["id"] as? String)
            #expect(row.shotID == cli["shotID"] as? String)
            #expect(row.takeID == cli["takeID"] as? String)
            #expect(row.inFrame == cli["inFrame"] as? Int)
            #expect(row.outFrameExclusive == cli["outFrameExclusive"] as? Int)
            #expect(row.sourceFrameCount == cli["sourceFrameCount"] as? Int)
            #expect(row.timelineStartFrame == cli["timelineStartFrame"] as? Int)
            #expect(row.timelineEndFrameExclusive == cli["timelineEndFrameExclusive"] as? Int)
        }
    }
}
