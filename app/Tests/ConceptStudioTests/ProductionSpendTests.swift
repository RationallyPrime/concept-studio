import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
struct ProductionSpendTests {
    @Test func estimatesSurviveRecoveryChoiceAndReopenWithoutCountingTheSameJobTwice() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Kitchen")
        let shot = scene.shots[0].id
        let endpoint = try #require(URL(string: "https://api.runpod.ai/v2/kitchen"))
        var recovered = ComputeJob(kind: .render, origin: root, state: .unknown)
        recovered.request = .productionTake(sceneID: scene.id, shotID: shot)
        recovered.externalEndpoint = endpoint
        recovered.remoteID = "first"
        recovered.cost = 0.01
        var first = try await ProductionMovieFixture.deliver(in: project, sceneID: scene.id, shotID: shot, frames: 124)
        first.cost.gpuCost = 0.21
        first.execution.server = endpoint
        first.execution.promptID = "first"
        try project.saveTake(first, sceneID: scene.id)
        func attempt(_ price: Double, remote: String) -> TakeRecord {
            var row = TakeRecord(
                takeID: UUID(), shotID: shot, sceneRevision: scene.revision, request: first.request, inputs: []
            )
            row.execution.server = endpoint
            row.execution.promptID = remote
            row.execution.state = .done
            row.cost.gpuCost = price
            return row
        }

        try project.saveTake(attempt(0.22, remote: "second"), sceneID: scene.id)
        var failed = attempt(0.14, remote: "retry")
        failed.execution.state = .failed
        failed.origin = "replay"
        try project.saveTake(failed, sceneID: scene.id)
        let movie = try #require(first.completedMovie)
        var repair = attempt(0.17, remote: "repair")
        repair.repair = try TakeRepair(
            operation: .span, frames: 0 ..< 22, output: movie, change: "The spoon stays still.", region: nil
        )
        try project.saveTake(repair, sceneID: scene.id)
        var finish = attempt(0.26, remote: "finish")
        finish.finish = try SceneFinish(
            placementID: nil, sourceTakeID: first.id, sourceDigest: movie.digest,
            trim: 0 ..< 124, settings: .upscale, media: #require(movie.media)
        )
        try project.saveTake(finish, sceneID: scene.id)

        var other = ComputeJob(kind: .render, origin: root.appendingPathComponent("other"), state: .done)
        other.request = recovered.request
        other.cost = 99
        let jobs = [recovered, other]
        let before = ProductionSpend(project, jobs: jobs)
        #expect(before.lines.count == 5)
        let winning = try #require(before.lines.first { $0.remoteID == "first" })
        #expect(winning.operation == "Take" && winning.state == .done && winning.estimate == 0.21)
        #expect(winning.title == scene.name + " · " + scene.shots[0].name)
        var orphan = ComputeJob(kind: .render, origin: root, state: .waiting)
        orphan.request = recovered.request
        orphan.cost = 0.05
        let unpaired = ProductionSpend(project, jobs: jobs + [orphan])
        let orphanLine = try #require(unpaired.lines.first { $0.id == orphan.id })
        #expect(orphanLine.title == winning.title && orphanLine.estimate == 0.05)
        #expect(before.perChoice == nil)
        #expect(before.lines.first(where: { $0.operation == "Retry" })?.state == .failed)
        #expect(before.lines.contains { $0.operation == repair.repair?.title })
        #expect(before.lines.contains { $0.operation == finish.finish?.title })
        let choice = try await project.prepareChoice(sceneID: scene.id, shotID: shot, takeID: first.id)
        try project.commitChoice(choice)
        let after = try ProductionSpend(ProductionProject.open(at: root), jobs: jobs)
        #expect(after.lines.count == 5 && after.known == before.known)
        #expect(try abs(#require(after.perChoice) - 1) < 0.0001)
        var missing = attempt(0, remote: "lost")
        missing.cost.gpuCost = nil
        missing.execution.state = .unknown
        try project.saveTake(missing, sceneID: scene.id)
        let uncertain = ProductionSpend(project, jobs: jobs)
        #expect(uncertain.known == after.known && uncertain.perChoice == nil)
        #expect(uncertain.lines.filter { $0.estimate == nil }.count == 1)
    }
}
