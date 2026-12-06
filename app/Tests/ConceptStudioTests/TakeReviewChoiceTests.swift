import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

@Suite("Production chosen takes")
@MainActor
struct TakeReviewChoiceTests {
    @Test func laterDeliveryPreservesChoiceAndShorterReplacementRequiresExplicitTrimApproval() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Arrival")
        let shot = try #require(scene.shots.first)
        let first = try await Self.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 9)
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: first.id)
        try project.commitChoice(choice)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        var trimmed = try project.edit(for: scene.id)
        trimmed.placements[0].inFrame = 2
        trimmed.placements[0].outFrameExclusive = 7
        try AtomicFile.write(JSONEncoder().encode(trimmed), to: project.editURL(for: scene.id))

        let later = try await Self.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        let reopened = try ProductionProject.open(at: root)
        #expect(try reopened.edit(for: scene.id) == trimmed)
        let preview = try await reopened.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: later.id)
        #expect(preview.affected == ["Placement 1: frames 2–6 → 2–3."])
        // Dismissing the alert drops the preview; neither publication nor preparation writes scene.json.
        #expect(try ProductionProject.open(at: root).edit(for: scene.id) == trimmed)

        try reopened.addToScene(shotID: shot.id, sceneID: scene.id)
        #expect(throws: StudioError.self) { try reopened.commitChoice(preview) }
        let fresh = try await reopened.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: later.id)
        try reopened.commitChoice(fresh)
        let result = try ProductionProject.open(at: root).edit(for: scene.id)
        #expect(result.chosenTakeByShot[shot.id] == later.id.uuidString)
        #expect(result.placements.count == 2)
        #expect(result.placements[0].inFrame == 2)
        #expect(result.placements[0].outFrameExclusive == 4)
        #expect(result.placements[1].inFrame == nil)
        #expect(result.placements[1].outFrameExclusive == nil)
    }

    @Test func missingOrForeignMovieCannotBeChosen() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Window")
        let shot = try #require(scene.shots.first)
        let a = try await Self.deliver(in: project, sceneID: scene.id, shotID: shot.id, frames: 4)
        var b = TakeRecord(
            takeID: UUID(),
            shotID: shot.id,
            sceneRevision: scene.revision,
            request: a.request,
            inputs: []
        )
        b.outputs = a.outputs
        try project.saveTake(b, sceneID: scene.id)
        await #expect(throws: StudioError.self) {
            try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: b.id)
        }
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot.id, takeID: a.id)
        try FileManager.default.removeItem(at: choice.output)
        #expect(throws: StudioError.self) { try project.commitChoice(choice) }
        #expect(try project.edit(for: scene.id).chosenTakeByShot.isEmpty)
    }

    private static func deliver(
        in project: ProductionProject,
        sceneID: String,
        shotID: String,
        frames: Int
    ) async throws -> TakeRecord {
        let id = UUID()
        let folder = try project.takeFolder(sceneID: sceneID, shotID: shotID, id: id).appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let url = folder.appendingPathComponent("movie.mov")
        try ProductionMovieFixture.copyNumbered(first: frames == 9 ? 0 : 8, frames: frames, to: url)
        let request = TakeRequest(recipeID: .clip, seed: 4211, expectedFrameCount: frames, graph: [:])
        var take = TakeRecord(takeID: id, shotID: shotID, sceneRevision: 1, request: request, inputs: [])
        take.outputs = try await [TakeOutput(
            server: .init(filename: "movie.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(url, within: project.directory),
            format: "mov", byteCount: Data(contentsOf: url).count, digest: RunArtifacts.sha256(of: url),
            downloadedAt: Date(), media: TakeMedia.measure(url)
        )]
        take.execution.state = .done
        try project.saveTake(take, sceneID: sceneID)
        return take
    }
}
