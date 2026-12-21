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
            using: ResolvedEndpoint(client: MiddleOfPlacementReviewStub())
        )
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

private struct MiddleOfPlacementReviewStub: ModelClient {
    let requestedModel = "editorial-review-fixture"

    func request(
        instructions _: String, messages _: [ChatMessage], output _: OutputRequest, settings _: RequestSettings,
        onPartialText _: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        ModelReply(text: """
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
        """, servedModel: requestedModel)
    }
}
