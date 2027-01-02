import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

/// One placement of an eight-frame take delivered at 48 fps: two source frames to every 24 fps edit frame.
@MainActor
private struct FastTakeFixture {
    let root: URL
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let take: TakeRecord
    let placementID: UUID

    static func make() async throws -> Self {
        let root = temporaryTestDirectory("review-48fps")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        var project = try ProductionProject.create(at: root, name: "Fast take")
        let scene = try project.createScene(named: "Finished at 48")
        let shot = try #require(scene.shots.first)
        let id = UUID()
        let folder = try project.takeFolder(sceneID: scene.id, shotID: shot.id, id: id)
            .appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("movie.mov")
        try ProductionMovieFixture.copy("finished-1-5-48fps", ext: "mov", to: movie)
        let request = TakeRequest(recipeID: .clip, seed: 4211, expectedFrameCount: 8, graph: [:])
        var take = TakeRecord(takeID: id, shotID: shot.id, sceneRevision: 1, request: request, inputs: [])
        take.outputs = try await [TakeOutput(
            server: .init(filename: "movie.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: project.directory), format: "mov",
            byteCount: Data(contentsOf: movie).count, digest: RunArtifacts.sha256(of: movie), downloadedAt: Date(),
            media: TakeMedia.measure(movie)
        )]
        take.execution.state = .done
        try project.saveTake(take, sceneID: scene.id)
        try await project.commitChoice(project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: id))
        let before = try project.edit(for: scene.id)
        let placementID = UUID()
        try project.updatePlacements(
            for: scene.id, edit: before, placements: [.init(placementID: placementID, shotID: shot.id)]
        )
        return Self(root: root, project: project, scene: scene, shot: shot, take: take, placementID: placementID)
    }
}

@MainActor
@Suite("Editorial review on takes that are not 24 fps", .serialized)
struct EditorialReviewCadenceTests {
    @Test func aShorterEndIsComparedWhereTheCutChanges() async throws {
        let f = try await FastTakeFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let edit = try f.project.edit(for: f.scene.id)
        let cut = try await f.project.resolveCut(scene: f.scene, edit: edit)
        let trim = try #require(try await DirectorCutChange.prepare(
            .trim(0 ... 3), for: f.placementID, in: f.project, scene: f.scene, edit: edit, cut: cut
        ))
        // Four of the take's frames play in two frames of the cut.
        #expect(trim.atFrame == 2)
    }

    @Test func aCropOnPartOfAPlacementIsRefusedWhereSplittingWouldChangeTheSceneLength() async throws {
        let f = try await FastTakeFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }
        #expect(engine.cutRows.map(\.sourceFrameCount) == [8] && engine.totalCutFrames == 4)

        func crop(_ frames: Range<Int>) -> EditorialAlternative {
            .cropAudition(.init(
                id: UUID(), label: "Tighter on \(frames)", placementID: f.placementID,
                sourceStartFrame: frames.lowerBound, sourceEndFrameExclusive: frames.upperBound,
                crop: .centered(zoom: 1.5)
            ))
        }
        // Frames 3–5 start halfway through an edit frame: the three parts would round to 2 + 2 + 1 edit frames.
        let offGrid = crop(3 ..< 6), onGrid = crop(2 ..< 6)
        var session = engine.session
        session.notes[0].alternatives += [offGrid, onGrid]
        let noteID = session.notes[0].id
        try await engine.replaceSession(session)
        let saved = try Data(contentsOf: f.project.editURL(for: f.scene.id))

        await engine.selectAlternative(offGrid.id, in: noteID)
        #expect(engine.activeCropAudition == nil && engine.lastNotice?.contains("scene’s length") == true)
        await #expect(throws: StudioError.self) {
            try await engine.accept(alternativeID: offGrid.id, in: noteID)
        }
        #expect(try Data(contentsOf: f.project.editURL(for: f.scene.id)) == saved)

        // Frames 2–5 are exactly edit frames 1–2, so the same crop there keeps every part's length.
        try await engine.accept(alternativeID: onGrid.id, in: noteID)
        #expect(engine.cutRows.map(\.inFrame) == [0, 2, 6] && engine.cutRows.map(\.outFrameExclusive) == [2, 6, 8])
        #expect(engine.totalCutFrames == 4)
    }

    @Test func assistantNoteOffsetsInTimelineFramesNameTheSourceFramesShownThere() async throws {
        let f = try await FastTakeFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let edit = try f.project.edit(for: f.scene.id)
        let cut = try await f.project.resolveCut(scene: f.scene, edit: edit)

        // Edit frames 1–2 of the placement show source frames 2–5 of the 48 fps take.
        let review = try await EditorialReviewAssistant.reviewCut(
            project: f.project, scene: f.scene, edit: edit, cut: cut,
            using: StudioSession.withLab(film: f.project), transport: middleOfPlacement
        ).session
        let note = try #require(review.notes.first)
        #expect(note.timelineRange == 1 ..< 3)
        #expect(note.sourceRange == 2 ..< 6)
        guard case let .proposedRepair(repair) = try #require(note.alternatives.first) else {
            Issue.record("Expected the proposed repair.")
            return
        }
        #expect(repair.sourceRange == 2 ..< 6)
    }
}

extension EditorialReviewCadenceTests {
    /// A finish replaces the placement's range with the finished movie's, which starts at zero; the in- and
    /// out-points and frame times stay the original take's.
    @Test func noteOffsetsOnAFinishedPlacementStillFollowTheOriginalTakesFrames() {
        let takeTimes = (0 ... 9).map { TakeReviewTiming.shotTime($0) }
        var finished = SceneCut.Placement(
            id: UUID(), name: "Finished", source: nil,
            range: CMTimeRange(start: .zero, duration: TakeReviewTiming.shotTime(4)),
            frameCount: 9, inFrame: 1, outFrameExclusive: 5
        )
        finished.frameTimes = takeTimes
        #expect(EditorialReviewAssistant.sourceFrames(showing: 0 ..< 4, of: 4, in: finished) == 1 ..< 5)
        #expect(EditorialReviewAssistant.sourceFrames(showing: 1 ..< 3, of: 4, in: finished) == 2 ..< 4)
    }
}

@MainActor
@Suite("Editorial review notes after an accepted edit", .serialized)
struct EditorialReviewReanchorTests {
    @Test func aHeadTrimMovesTheAcceptedNoteAndAnotherNoteOnTheSamePlacement() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene, contextFrames: 0)
        defer { engine.tearDown() }

        // P1 plays source 2–5 at timeline 0–3. A second note marks source frame 4, at timeline 2.
        var session = engine.session
        let first = try #require(session.notes.firstIndex(where: { $0.placementID == f.p1 }))
        let accepted = session.notes[first].id
        let dropHead = EditorialAlternative.trimAudition(.init(
            id: UUID(), label: "Start P1 a frame later", placementID: f.p1, inFrame: 3, outFrameExclusive: 6
        ))
        session.notes[first].alternatives.append(dropHead)
        let moment = EditorialReviewNote(
            id: UUID(), ordinal: session.notes.count + 1, title: "Frame 4 of P1", body: "One frame.",
            placementID: f.p1, shotID: f.shot.id, expectedTakeID: f.take1.id.uuidString,
            timelineStartFrame: 2, timelineEndFrameExclusive: 3, contextBeforeFrames: 0, contextAfterFrames: 0,
            sourceStartFrame: 4, sourceEndFrameExclusive: 5, alternatives: [], decision: .pending,
            baselineRevision: session.baseline.revision
        )
        session.notes.append(moment)
        try await engine.replaceSession(session)

        try await engine.accept(alternativeID: dropHead.id, in: accepted)
        #expect(engine.cutRows[0].inFrame == 3 && engine.cutRows[0].timelineEndFrameExclusive == 3)

        // Source frame 4 is now the placement's second frame.
        let moved = try #require(engine.session.notes.first(where: { $0.id == moment.id }))
        #expect(moved.timelineRange == 1 ..< 2 && moved.sourceRange == 4 ..< 5)
        #expect(!engine.staleness(for: moved).isStale)

        // The accepted note covered the whole placement and still does, so "In the cut" plays the new span.
        let own = try #require(engine.session.notes.first(where: { $0.id == accepted }))
        #expect(own.timelineRange == 0 ..< 3 && own.sourceRange == 3 ..< 6)
        await engine.selectNote(accepted)
        #expect(engine.activeWindow == 0 ..< 3)
    }

    @Test func aTakeChoiceIsRefusedWhenTheCutWasEditedWhileItsMovieLoaded() async throws {
        let f = try await RepeatedTakeReviewFixture.make()
        defer { try? FileManager.default.removeItem(at: f.root) }
        let engine = try await EditorialReviewEngine.open(project: f.project, scene: f.scene)
        defer { engine.tearDown() }
        let note = try #require(engine.session.notes.first(where: { $0.placementID == f.p2 }))
        let swap = try #require(note.alternatives.first { if case .unusedTake = $0 { true } else { false } })

        // Accept reads the saved cut, then waits on media. Another editor trims P1 during that wait.
        let reviewed = try f.project.edit(for: f.scene.id)
        let accepting = Task { try await engine.accept(alternativeID: swap.id, in: note.id) }
        await Task.yield()
        #expect(try f.project.edit(for: f.scene.id) == reviewed, "Accept must still be running.")
        var outside = reviewed
        try outside.trim(f.p1, first: 2, last: 3, frameCount: 9)
        try f.project.saveEdit(outside, replacing: reviewed, for: f.scene.id)

        await #expect(throws: StudioError.self) { try await accepting.value }
        // The outside edit stands and the take was not swapped over it.
        #expect(try f.project.edit(for: f.scene.id) == outside)
    }
}

/// A note on edit frames 1–2 of the first placement.
private let middleOfPlacement = StandInLab { _ in
    """
    {
      "summary": "One moment in the middle of the placement.",
      "notes": [{
        "placementIndex": 0, "title": "Hand slips", "body": "Repair the middle of the placement.",
        "startOffsetFrames": 1, "endOffsetFrames": 3,
        "alternatives": [{
          "kind": "repair", "label": "Steady the hand", "takeID": null, "inFrame": null,
          "outFrameExclusive": null, "cropX": null, "cropY": null, "cropWidth": null, "cropHeight": null,
          "repairOperation": "region", "repairChange": "Keep the hand steady."
        }]
      }]
    }
    """
}
