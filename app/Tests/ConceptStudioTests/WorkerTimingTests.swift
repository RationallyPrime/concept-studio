import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

extension RunPodServerlessTests {
    @Test(arguments: [true, false])
    func movieKeepsReportedPhasesWithoutBillingThemAfterReconnect(valid: Bool) async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        let output = try f.project.attemptFolder(f.take, sceneID: f.sceneID).appendingPathComponent("outputs")
        var pages = try ServerlessMovie(output: output)
        try pages.save(movieStream(f.movieBytes))
        try pages.save([.object(["stats": .object([
            "stage_s": .double(2.125), "render_s": .int(11), "stream_s": .double(valid ? 0.75 : -1),
        ])])])
        try pages.finish()
        try await f.session.followHubRender(f.take, project: f.project, sceneID: f.sceneID)
        let reopened = try ProductionProject.open(at: f.root)
        let saved = try reopened.take(sceneID: f.sceneID, shotID: f.shotID, id: f.take.id)
        #expect(saved.execution.state == .done)
        #expect(saved.cost.serverlessExecutionMS == nil && saved.cost.gpuCost == nil)
        if valid {
            let timing = try #require(saved.execution.workerTiming)
            #expect(timing.stage == 2.125 && timing.render == 11 && timing.stream == 0.75)
        } else {
            #expect(saved.execution.workerTiming == nil)
        }
        #expect(await wire.runRequests == 0)
        #expect(await wire.streamRequests == 0)
    }
}
