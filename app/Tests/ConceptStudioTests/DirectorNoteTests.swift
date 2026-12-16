import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

@MainActor
@Suite("Director’s note", .serialized)
struct DirectorNoteTests {
    struct Fixture {
        let project: ProductionProject
        let scene: PrevisScene
        let earlier: SceneID
        let edit: SceneEdit
        let cut: SceneCut

        func note() async throws -> DirectorNote {
            try await .load(
                project: project, scene: scene, edit: edit, cut: cut, placementID: edit.placements[1].placementID,
                previousSceneID: earlier
            )
        }
    }

    func fixture(_ root: URL) async throws -> Fixture {
        var project = try ProductionProject.create(at: root)
        let earlier = try project.createScene(named: "Wardrobe")
        var scene = try project.createScene(named: "Answer")
        var answer = scene.shots[0]
        answer.name = "A moment to think"
        answer.id = UUID().uuidString
        scene.shots.append(answer)
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]), to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        for place in [earlier, scene] {
            var edit = SceneEdit()
            for shot in place.shots {
                var take = try await ProductionMovieFixture.deliver(
                    in: project, sceneID: place.id, shotID: shot.id, frames: 9, dialogue: true
                )
                take.runName = shot.name
                take.request.reviewedPrompt = shot.id == answer.id ? "He answers in the doorway." : "She waits."
                let outfit = place.id == earlier.id ? "red-tweed" : "raincoat"
                take.request.routes = [ShotRoute(slug: outfit, buildID: "v1", wornBy: "ava")]
                try project.saveTake(take, sceneID: place.id)
                edit.chosenTakeByShot[shot.id] = take.id.uuidString
                edit.append(shotID: shot.id)
            }
            if place.id == scene.id {
                edit.placements[0].outFrameExclusive = 3
                edit.placements[1].inFrame = 6
            }
            try project.saveEdit(edit, replacing: .init(), for: place.id)
        }
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        return Fixture(project: project, scene: scene, earlier: earlier.id, edit: edit, cut: cut)
    }

    @Test func bothSidesRestoreTwelveFramesWithSoundAndUndoTogether() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        let pause = try #require(note.pause)
        let movies = try f.cut.placements.map { try #require($0.url) }
        let digests = try movies.map(RunArtifacts.sha256(of:))
        let originalShots = try Data(contentsOf: f.project.shotsURL(for: f.scene.id))
        #expect(pause.changes.count == 2)
        #expect(pause.atFrame == 3)
        #expect(pause.preview.duration - f.cut.duration == CMTime(value: 1, timescale: 2))
        #expect(pause.preview.placements.map(\.url) == movies.map(Optional.init))
        #expect(pause.proposed.chosenTakeByShot == f.edit.chosenTakeByShot)
        #expect(pause.proposed.placements.map(\.placementID) == f.edit.placements.map(\.placementID))
        #expect(pause.proposed.placements[0].outFrameExclusive == nil)
        #expect(pause.proposed.placements[1].inFrame == nil)
        let clock = TakeReviewClock()
        defer { clock.pause() }
        try await pause.compare(with: f.cut, clock: clock)
        #expect(clock.reels.map(\.timing.endFrameExclusive) == [6, 18])
        #expect(clock.audible?.reel == clock.reels.last?.id)
        #expect(clock.audible?.index == nil)
        for reel in clock.reels {
            let asset = try #require(reel.player.currentItem?.asset)
            let video = try #require(try await asset.loadTracks(withMediaType: .video).first)
            let audio = try #require(try await asset.loadTracks(withMediaType: .audio).first)
            let pictures = try await video.load(.segments).map(\.timeMapping)
            let sound = try await audio.load(.segments).map(\.timeMapping)
            #expect(pictures.count == 2)
            #expect(pictures.map(\.source) == sound.map(\.source))
            #expect(pictures.map(\.target) == sound.map(\.target))
            #expect(sound.last?.target.end == reel.timing.timeline.end)
        }
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        try pause.apply(in: f.project)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.edit(for: f.scene.id) == pause.proposed)
        #expect(try movies.map(RunArtifacts.sha256(of:)) == digests)
        #expect(try Data(contentsOf: f.project.shotsURL(for: f.scene.id)) == originalShots)
        try pause.undo(in: reopened)
        #expect(try reopened.edit(for: f.scene.id) == f.edit)
    }

    @Test func insufficientOverlappingOrFinishedFootageCannotSupplyThePause() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        var short = f.edit
        short.placements[1].inFrame = 5
        var repeated = f.edit
        repeated.placements.removeLast()
        _ = repeated.repeatPlacement(repeated.placements[0].placementID)
        repeated.placements[1].inFrame = 6
        repeated.placements[1].outFrameExclusive = nil
        var finished = f.edit
        finished.sceneFinish = .upscale
        var repeatedTail = f.edit
        repeatedTail.append(shotID: f.scene.shots[0].id)
        repeatedTail.placements[2].inFrame = 3
        var repeatedHead = f.edit
        repeatedHead.append(shotID: f.scene.shots[1].id)
        repeatedHead.placements[2].outFrameExclusive = 6
        for edit in [short, repeated, finished, repeatedTail, repeatedHead] {
            let cut = try await f.project.resolveCut(scene: f.scene, edit: edit)
            let proposal = try await DirectorPause.prepare(
                project: f.project, scene: f.scene, edit: edit, cut: cut, index: 1
            )
            #expect(proposal == nil)
        }
        let pause = try #require(try await f.note().pause)
        try f.project.saveEdit(short, replacing: f.edit, for: f.scene.id)
        #expect(throws: StudioError.self) { try pause.apply(in: f.project) }
        try f.project.saveEdit(f.edit, replacing: short, for: f.scene.id)
        try pause.apply(in: f.project)
        try f.project.saveEdit(finished, replacing: pause.proposed, for: f.scene.id)
        #expect(throws: StudioError.self) { try pause.undo(in: f.project) }
        #expect(try f.project.edit(for: f.scene.id) == finished)
    }

    @Test func modelSeesTheActualEarlierCoatAndReturnsIndependentSourcePixelRegions() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        let model = NoteClient()
        let result = try await note.propose("Hand, coat, wait.", frames: 6 ..< 8, using: .init(client: model)).actions
        #expect(result.map(\.kind) == [.hand, .coat, .pause])
        let queued = Set([result[0].id])
        let revised = try await note.propose("Hand again.", frames: 8 ..< 9, using: .init(client: NoteClient())).actions
        #expect(!queued.contains(revised[0].id))
        let messages = await model.input
        #expect(messages.count(where: { if case .image = $0 { true } else { false } }) == 2)
        let text = messages.compactMap { if case let .text(value) = $0 { value } else { nil } }.joined(separator: "\n")
        #expect(text.contains("He answers in the doorway."))
        #expect(text.contains("Marked source frames 6–7"))
        #expect(text.contains("Wardrobe") && text.contains("ava wears red-tweed"))
        #expect(text.contains("restore frames 3–8") && text.contains("restore frames 0–5"))
        #expect(!text.contains(root.path))
        let media = note.current.media
        #expect(result[0].region(in: media) ==
            RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 32, y: 8, width: 16, height: 8))
        #expect(result[1].region(in: media) ==
            RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 0, y: 0, width: 32, height: 32))
        #expect(result[2].region(in: media) == nil)
        let bad = DirectorNote.Action(kind: .hand, change: "Fingers", box: [0, 0, 1500, 200])
        #expect(bad.region(in: media) == nil)

        var masks = Set<String>()
        for action in result where action.kind != .pause {
            let child = try await f.project.freezeRepair(
                parentID: note.current.take.id, sceneID: f.scene.id, shotID: note.current.take.shotID,
                operation: .region, frames: 6 ..< 8, change: action.change, region: action.region(in: media)
            )
            #expect(child.repair?.change == action.change)
            #expect(child.parentTakeID == note.current.take.id)
            try masks.insert(#require(child.inputs.first { $0.role == "mask" }?.digest))
        }
        #expect(masks.count == 2)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }

    @Test func failedContinuityLeavesHandAndPauseAvailableButTheActiveSourceIsRequired() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let baseline = try await f.note()
        let wardrobe = try #require(baseline.previous?.url)
        try Data("unreadable".utf8).write(to: wardrobe)
        for missing in [false, true] {
            if missing { try FileManager.default.removeItem(at: wardrobe) }
            let note = try await f.note()
            #expect(note.previous == nil)
            #expect(note.previousIssue?.contains("select another scene") == true)
            #expect(note.pause != nil)
            let model = NoteClient()
            let actions = try await note.propose("Hand", frames: 6 ..< 8, using: .init(client: model)).actions
            #expect(actions.first?.kind == .hand)
            let input = await model.input
            #expect(input.count(where: { if case .image = $0 { true } else { false } }) == 1)
        }
        try FileManager.default.removeItem(at: baseline.current.url)
        await #expect(throws: (any Error).self) { try await f.note() }
    }

    @Test func approveJustThePauseInTheSheetThenUndoWithNoComputeJobs() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let session = makeTestSession()
        session.production = f.project
        let model = NoteClient()
        let history = session.editHistory(for: f.scene.id)
        let sheet = DirectorNoteSheet(
            session: session, project: f.project, scene: f.scene, edit: f.edit, cut: f.cut,
            placementID: f.edit.placements[1].placementID, endpoint: { .init(client: model) }
        )
        let controls = ShotControls(content: sheet)
        defer { controls.close() }
        try await controls.write("Fix her hand, restore the coat, let him hesitate.", in: "Director’s instructions")
        try await controls.press("Propose changes")
        try await controls.requireText("Review hand and price…")
        try await controls.requireText("Review coat and price…")
        try await controls.press("Apply pause only")
        try await controls.requireText("Undo pause")
        #expect(try f.project.edit(for: f.scene.id) == history.done.last?.after)
        #expect(history.done.map(\.name) == ["pause"])
        try await controls.requireText("Review coat and price…")
        try await controls.requireText("Review hand and price…")
        try await controls.press("Undo pause")
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
        #expect(!history.canUndo && history.canRedo)
        #expect(session.compute.jobs.records.isEmpty)
        #expect(try f.project.takes(sceneID: f.scene.id, shotID: f.scene.shots[1].id).count == 1)
    }

    /// The note asks for three edits, one thing the app cannot do, and to keep the sound and the running time.
    @Test func theSheetShowsWhatEachEditKeepsAndWhatItCannotDo() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let session = makeTestSession()
        session.production = f.project
        let model = NoteClient(tail: #""keep":["sound","length"],"unsupported":["Make it rain"]"#)
        let sheet = DirectorNoteSheet(
            session: session, project: f.project, scene: f.scene, edit: f.edit, cut: f.cut,
            placementID: f.edit.placements[1].placementID, endpoint: { .init(client: model) }
        )
        let controls = ShotControls(content: sheet)
        defer { controls.close() }
        try await controls.write("Keep the sound and the length.", in: "Director’s instructions")
        try await controls.press("Propose changes")
        try await controls.requireText("• Make it rain")
        try await controls.requireText("You asked to keep this.")
        try await controls.requireText("The take’s soundtrack is copied.")
        #expect(RevisionScope.pause.conflicts(with: [.sound, .length]) == [.sound, .length])
        #expect(session.compute.jobs.records.isEmpty)
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }

    /// Each promise has to match the request that would really be frozen.
    @Test func repairPromisesMatchTheFrozenRequest() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let take = try await f.note().current.take
        let media = try #require(take.completedMovie?.media)
        let region = RepairRegion(sourceWidth: 64, sourceHeight: 32, x: 8, y: 2, width: 12, height: 4)
        for (operation, broken) in [
            (TakeRepair.Operation.region, [RevisionScope.Part.performance]), (.span, [.picture, .performance]),
        ] {
            let scope = RevisionScope.repair(operation, frames: 6 ..< 8, media: media)
            #expect(scope.conflicts(with: Set(RevisionScope.Part.allCases)) == broken)
            let child = try await f.project.freezeRepair(
                parentID: take.id, sceneID: f.scene.id, shotID: take.shotID, operation: operation,
                frames: 6 ..< 8, change: "Hand", region: operation == .region ? region : nil
            )
            let graph = H3CockpitGraph.Draft(child.request.graph)
            // The marked frames alone, with no ramp into their neighbours.
            #expect(graph.input("20", "frame_start") == .int(6) && graph.input("20", "frame_end") == .int(7))
            #expect(graph.input("20", "ramp_frames") == .int(0))
            #expect((graph.input("20", "mask") != nil) == (operation == .region))
            // The save node takes its soundtrack from the parent movie.
            #expect(graph.input("71", "source") == .array([.string("10"), .int(1)]))
            #expect(child.request.expectedFrameCount == media.frameCount)
        }
        #expect(RevisionScope.repair(.dialogue, frames: 6 ..< 8, media: media)
            .conflicts(with: [.picture, .performance, .sound, .length]) == [.performance, .sound])
        #expect(TakeRepair.regionIssue(take, frames: 6 ..< 8) == nil)
        #expect(TakeRepair.regionIssue(take, frames: 6 ..< 20)?.contains("interval") == true)
        var ltx = take
        ltx.request.renderModel = .ltx25
        #expect(TakeRepair.regionIssue(ltx, frames: 6 ..< 8)?.contains("require an H3 take") == true)
    }

    @Test func aProposalStopsWhenItsTakeOrTrimChangesButSurvivesThePause() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        let pause = try #require(note.pause)
        try note.requireCurrent(6 ..< 8, in: f.project)
        try pause.apply(in: f.project)
        try note.requireCurrent(6 ..< 8, in: f.project)
        try pause.undo(in: f.project)

        var trimmed = f.edit
        trimmed.placements[1].inFrame = 7
        try f.project.saveEdit(trimmed, replacing: f.edit, for: f.scene.id)
        #expect(throws: StudioError.self) { try note.requireCurrent(6 ..< 8, in: f.project) }
        try f.project.saveEdit(f.edit, replacing: trimmed, for: f.scene.id)

        var project = f.project
        let other = try await ProductionMovieFixture.deliver(
            in: project, sceneID: f.scene.id, shotID: note.current.take.shotID, frames: 9, dialogue: true
        )
        try project.saveTake(other, sceneID: f.scene.id)
        var rechosen = f.edit
        rechosen.chosenTakeByShot[other.shotID] = other.id.uuidString
        try project.saveEdit(rechosen, replacing: f.edit, for: f.scene.id)
        #expect(throws: StudioError.self) { try note.requireCurrent(6 ..< 8, in: project) }
    }

    @Test func aFailedModelCallProposesNothing() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let f = try await fixture(root)
        let note = try await f.note()
        // A promise outside the app's own list is refused, and nothing is substituted for it.
        let model = NoteClient(tail: #""keep":["everything"],"unsupported":[]"#)
        await #expect(throws: (any Error).self) {
            try await note.propose("Hand", frames: 6 ..< 8, using: .init(client: model))
        }
        #expect(try f.project.edit(for: f.scene.id) == f.edit)
    }
}

actor NoteClient: ModelClient {
    nonisolated let requestedModel = "note-fixture"
    private(set) var input: [UserContent] = []
    var tail = #""keep":[],"unsupported":[]"#

    init(tail: String? = nil) {
        if let tail { self.tail = tail }
    }

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        #expect(output.name == "DirectorNote")
        input = messages.flatMap(\.content)
        return ModelReply(text: """
        {"actions":[
          {"kind":"hand","change":"Relax the left hand.","box":[500,250,750,500]},
          {"kind":"coat","change":"Match the red tweed coat.","box":[0,0,500,1000]},
          {"kind":"pause","change":"Let him hesitate.","box":[]}
        ],\(tail)}
        """, servedModel: requestedModel)
    }
}
