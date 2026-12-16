import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

extension RunPodServerlessTests {
    /// The scene's planning file is damaged while a paid take is still on RunPod.
    @Test func aPaidTakeIsCollectedOnceWhenItsSceneCannotBeOpened() async throws {
        let wire = ServerlessLifecycleWire(streams: [], status: ("COMPLETED", nil, 7200))
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        await wire.enqueueStreams([.items(state: "COMPLETED", items: movieStream(f.movieBytes))])
        let sceneFile = f.project.shotsURL(for: f.sceneID)
        let intact = try Data(contentsOf: sceneFile)
        let damaged = Data("{ not json".utf8)
        try damaged.write(to: sceneFile)
        let reopened = try ProductionProject.open(at: f.root)
        try #require(reopened.brokenScenes.map(\.id) == [f.sceneID])

        let row = try #require(f.session.compute.jobs.records.first)
        f.session.checkComputeJob(row)
        await f.session.task?.value
        #expect(f.session.errorMessage == nil)
        let done = try #require(f.session.compute.jobs.records.first)
        #expect(done.state == .done && done.cost == 0.005)
        #expect(done.detail.contains(f.take.id.uuidString))
        let reads = await wire.streamRequests

        // The scene file is untouched, and no new take can enter the broken scene.
        #expect(try Data(contentsOf: sceneFile) == damaged)
        let another = TakeRecord(
            takeID: UUID(), shotID: f.shotID, sceneRevision: f.take.sceneRevision,
            request: f.take.request, inputs: []
        )
        #expect(throws: StudioError.self) { try reopened.publishNewTake(another, sceneID: f.sceneID) }

        // Once the file is restored the take is in its shot, playable, with nothing sent twice.
        try intact.write(to: sceneFile)
        let restored = try ProductionProject.open(at: f.root)
        let saved = try #require(restored.takes(sceneID: f.sceneID, shotID: f.shotID).first)
        #expect(saved.id == f.take.id && saved.execution.state == .done)
        let movie = try #require(saved.outputs.first { $0.role == .playable })
        #expect(try Data(contentsOf: f.root.appendingPathComponent(movie.relativePath)) == f.movieBytes)
        f.session.checkComputeJob(done)
        await f.session.task?.value
        #expect(await wire.runRequests == 0)
        #expect(await wire.streamRequests == reads)
    }

    @Test func anUncertainChargeStaysVisibleWhenTheSceneCannotBeOpened() async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        var row = try #require(f.session.compute.jobs.records.first)
        row.remoteID = nil
        row.state = .unknown
        row.serverlessExpiry = .distantFuture
        f.session.compute.jobs.restore([row])
        var take = f.take
        take.execution.promptID = nil
        take.execution.state = .unknown
        try f.project.saveTake(take, sceneID: f.sceneID)
        try Data("{ not json".utf8).write(to: f.project.shotsURL(for: f.sceneID))
        f.session.checkComputeJob(row)
        await f.session.task?.value
        #expect(f.session.errorMessage?.contains("may be billing") == true)
        #expect(f.session.compute.jobs.records == [row])
        #expect(f.session.needsCloseConfirmation)
        #expect(await wire.runRequests == 0)
    }
}
