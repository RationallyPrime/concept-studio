@testable import ConceptStudio
import Foundation
import Testing

extension RunPodServerlessTests {
    /// The take was submitted before a relaunch, so nothing in the app is following it.
    @Test(arguments: [true, false])
    func aTakeLeftRenderingIsCollectedOnceItFinishes(computeSavedTheID: Bool) async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        if !computeSavedTheID {
            // Studio quit between the two saves.
            try f.project.saveTake(f.take, sceneID: f.sceneID)
            var row = try #require(f.session.compute.jobs.records.first)
            row.remoteID = nil
            row.state = .unknown
            row.serverlessExpiry = .distantFuture
            f.session.compute.jobs.restore([row])
        }
        await f.session.collectFinishedServerlessRenders()
        #expect(f.session.compute.jobs.records.first?.state == (computeSavedTheID ? .submitted : .unknown))
        #expect(!f.session.busy)
        #expect(await wire.statusRequests == 1)
        #expect(await wire.streamRequests == 0)

        await wire.setStatus("COMPLETED", executionTime: 18000)
        await wire.enqueueStreams([
            .items(state: "COMPLETED", items: movieStream(f.movieBytes)), .items(state: "COMPLETED", items: []),
        ])
        f.session.errorMessage = "Something else went wrong."
        await f.session.collectFinishedServerlessRenders()
        let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.take.id)
        #expect(saved.execution.state == .done && saved.outputs.count == 1)
        #expect(f.session.compute.jobs.records.first?.state == .done)
        #expect(f.session.errorMessage == "Something else went wrong.")
        #expect(await wire.runRequests == 0)
    }

    /// A worker that starts after the links expired would be paid to fail.
    @Test func aTakeLeavesTheQueueBeforeItsLinksExpire() async throws {
        let wire = ServerlessLifecycleWire(streams: [
            .items(state: "IN_QUEUE", items: []), .items(state: "CANCELLED", items: []),
        ], status: ("CANCELLED", nil, nil))
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        var row = try #require(f.session.compute.jobs.records.first)
        row.linksExpire = Date().addingTimeInterval(60)
        f.session.compute.jobs.restore([row])
        await #expect(throws: RenderLinks.Expired.self) {
            try await f.session.followHubRender(f.take, project: f.project, sceneID: f.sceneID)
        }
        #expect(await wire.cancelRequests == 1)
        let saved = try f.project.take(sceneID: f.sceneID, shotID: f.shotID, id: f.take.id)
        #expect(saved.execution.state == .failed)
        #expect(saved.execution.failure == RenderLinks.Expired().localizedDescription)
    }

    @Test func aDroppedConnectionIsCollectedWithItsErrorStillOnScreen() async throws {
        let wire = ServerlessLifecycleWire(streams: [.fail(.networkConnectionLost)])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        try f.session.checkComputeJob(#require(f.session.compute.jobs.records.first))
        await f.session.task?.value
        #expect(f.session.errorMessage != nil && f.session.compute.jobs.records.first?.state == .unknown)

        await wire.setStatus("COMPLETED", executionTime: 18000)
        await wire.enqueueStreams([
            .items(state: "COMPLETED", items: movieStream(f.movieBytes)), .items(state: "COMPLETED", items: []),
        ])
        await f.session.collectFinishedServerlessRenders()
        #expect(f.session.compute.jobs.records.first?.state == .done)
        #expect(f.session.errorMessage == nil)
    }

    @Test func aLostReplyIsSentAgainWithoutRenderingAgain() async throws {
        let wire = ServerlessLifecycleWire(streams: [])
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        await wire.enqueueStreams([
            .items(state: "COMPLETED", items: movieStream(f.movieBytes, missing: true)),
            .items(state: "COMPLETED", items: []),
            .items(state: "COMPLETED", items: movieStream(f.movieBytes)),
            .items(state: "COMPLETED", items: []),
        ])
        let client = RunPodServerless(key: "rpa_c2_fixture", transport: wire, render: .nativeH3)
        let pages = try await f.session.collectServerlessMovie(
            client, job: "rp-job-1", endpoint: f.endpoint, takeID: f.take.id,
            output: f.root.appendingPathComponent("outputs"), take: f.take
        )
        let movie = f.root.appendingPathComponent("sent-again.mp4")
        _ = try pages.assemble(to: movie)
        #expect(try Data(contentsOf: movie) == f.movieBytes)
        #expect(await wire.runRequests == 1)
        #expect(pages.resends == ["rp-reconnect-1"])
        await wire.setStatus("COMPLETED", executionTime: 5000)
        let status = await f.session.renderStatus(
            of: "rp-job-1", resends: pages.resends, with: client, on: f.endpoint
        )
        #expect(status?.executionMilliseconds == 10000)
    }

    @Test func automaticCollectionLeavesOtherWorkAloneAndGivesUpAfterThreeTries() async throws {
        let wire = ServerlessLifecycleWire(streams: [], status: ("UNREACHABLE", nil, nil))
        let f = try await makeServerlessTakeFixture(wire: wire)
        defer { f.cleanup() }
        let jobs = f.session.compute.jobs
        await f.session.collectFinishedServerlessRenders()
        #expect(f.session.errorMessage == nil && jobs.records.first?.state == .submitted)

        await wire.setStatus("COMPLETED")
        f.session.busy = true
        await f.session.collectFinishedServerlessRenders()
        #expect(await wire.statusRequests == 1)
        f.session.busy = false

        jobs.resolveBookmark = { _ in throw StudioError.message("The project folder is missing.") }
        var ledger = JobLedger()
        var told: [WorkEvent.Kind] = []
        func look() {
            let waiting = Set(jobs.records.filter { f.session.compute.needsCollecting($0) }.map(\.id))
            told += ledger.events(from: jobs.records, waiting: waiting).map(\.kind)
        }
        look()
        for attempt in 1 ... 5 {
            await f.session.collectFinishedServerlessRenders()
            look()
            // The person hears about it once, and only when Studio has stopped trying.
            #expect(told == (attempt < 3 ? [] : [.takeToCollect]))
        }
        #expect(await wire.statusRequests == 4)
        #expect(await wire.streamRequests == 0)
        #expect(f.session.errorMessage == "The project folder is missing.")
    }

    @Test func theMacStaysAwakeUntilAServerlessTakeIsSavedOrExpires() async throws {
        let f = try await makeServerlessTakeFixture(wire: ServerlessLifecycleWire(streams: []))
        defer { f.cleanup() }
        let compute = f.session.compute
        #expect(compute.keepsMacAwake)
        var row = try #require(compute.jobs.records.first)
        row.serverlessExpiry = .distantPast
        compute.jobs.restore([row])
        #expect(!compute.keepsMacAwake)
        row.serverlessExpiry = .distantFuture
        compute.jobs.restore([row])
        #expect(compute.keepsMacAwake)
        // A finished result that couldn't be saved is still tried again until RunPod drops it.
        try compute.jobs.update(row.id, state: .retained)
        #expect(compute.keepsMacAwake)
        row = try #require(compute.jobs.records.first)
        #expect(!compute.needsCollecting(row))
        row.finishedAt = Date(timeIntervalSinceNow: -1260)
        #expect(compute.needsCollecting(row))
        row.finishedAt = Date(timeIntervalSinceNow: -1801)
        compute.jobs.restore([row])
        #expect(!compute.keepsMacAwake)
        try compute.jobs.update(row.id, state: .done)
        #expect(!compute.keepsMacAwake)
        compute.buildingServerless = true
        #expect(compute.keepsMacAwake)
        compute.buildingServerless = false
        #expect(!compute.keepsMacAwake)
    }
}
