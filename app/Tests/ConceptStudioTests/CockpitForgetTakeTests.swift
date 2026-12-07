import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
extension CockpitComfyClientTests {
    /// Forgetting a submitted take deletes its receipt, so its Compute job must close too: nothing else could
    /// reconcile it, and an open job would hold the GPU slot and block every later job.
    @Test func forgettingASubmittedTakeReleasesItsComputeSlot() async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let graphURL = folder.appending(path: "workflow.json")
        try AtomicFile.write(JSONValue.object(H3CockpitGraphTests().graphFixture()).pythonDumpsData(), to: graphURL)
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"take-1"}"#), .init("{}", status: 502),
        ])
        defer { session.invalidateAndCancel() }
        let run = H3CockpitRun(project: folder, preferences: prefs, session: session, graphURL: graphURL)
        let list = ComputeJobTests.withGrants()
        run.computeJobs = list
        run.server = "https://comfy.invalid"
        run.inputs?.scene = "A departing train."
        run.render()
        await run.task?.value
        #expect(run.hasPending && list.records.first?.state.occupiesGPU == true)

        run.forget()
        #expect(!run.hasPending && run.problem.isEmpty)
        let job = try #require(list.records.first)
        #expect(job.state == .failed && !job.state.occupiesGPU)
    }
}
