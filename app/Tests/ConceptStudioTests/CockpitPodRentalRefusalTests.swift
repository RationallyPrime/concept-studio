import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

/// RunPod refusing to start a stopped render pod, and a render pod removed outside the app.
extension CockpitPodRentalTests {
    @Test func aResumeRefusedByAFullHostLeavesTheRentalStoppedAndRemovable() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComputeStore(preferences: preferences, url: directory.appending(path: "compute.json"))
        let compute = ComputeService(gpu: makeWorkspace(wire, preferences), rental: rental, store: store)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        try rental.save(.init(
            name: "ConceptStudioCockpit-test", account: SavedPod.fingerprint("configured-key"),
            gpuID: offer.gpuID, approvedRate: offer.price, id: "exact123"
        ))
        #expect(await rental.stop())
        #expect(rental.receipt?.stopped == true)

        await wire.refuseStartsForFullHost()
        await rental.resume(rental.quote(offer))
        let problem = [rental.problem, compute.problem].compactMap(\.self).joined()
        #expect(problem.contains("no free GPU on this pod's machine"))
        #expect(rental.receipt?.stopped == true)
        #expect(rental.receipt?.resumeUnconfirmed == nil)
        #expect(!rental.mayBeBilling)

        // Stop on a pod that never started is already satisfied; RunPod's 409 must not strand the rental.
        #expect(await rental.stop())
        #expect(!rental.mayBeBilling)

        // Removed in RunPod's console: the app lets go of it instead of waiting on a readback.
        await wire.removeOutsideTheApp()
        await rental.refresh(userInitiated: true)
        #expect(rental.receipt == nil)
        #expect(rental.recoveryNotice?.contains("exact123") == true)
    }

    @Test func aResumeWhoseReplyIsLostStaysUnconfirmedEvenIfThePodStillReadsStopped() async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComputeStore(preferences: preferences, url: directory.appending(path: "compute.json"))
        let compute = ComputeService(gpu: makeWorkspace(wire, preferences), rental: rental, store: store)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        try rental.save(.init(
            name: "ConceptStudioCockpit-test", account: SavedPod.fingerprint("configured-key"),
            gpuID: offer.gpuID, approvedRate: offer.price, id: "exact123"
        ))
        #expect(await rental.stop())

        // RunPod may have accepted the start: an old EXITED row is no proof it was refused.
        await wire.loseStartResponse()
        await rental.resume(rental.quote(offer))
        #expect(rental.receipt?.resumeUnconfirmed == true)
        #expect(rental.mayBeBilling)
        withExtendedLifetime(compute) {}
    }

    @Test(arguments: [true, false])
    func onlyRunPodsRefusalToStopAStoppedPodSettlesAnUnconfirmedResume(refused: Bool) async throws {
        let wire = CockpitRentalWire()
        let preferences = Self.preferences()
        let rental = Self.model(preferences, wire: wire)
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = ComputeStore(preferences: preferences, url: directory.appending(path: "compute.json"))
        let compute = ComputeService(gpu: makeWorkspace(wire, preferences), rental: rental, store: store)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        try rental.save(.init(
            name: "ConceptStudioCockpit-test", account: SavedPod.fingerprint("configured-key"),
            gpuID: offer.gpuID, approvedRate: offer.price, id: "exact123"
        ))
        #expect(await rental.stop())
        await wire.loseStartResponse()
        await rental.resume(rental.quote(offer))
        #expect(rental.receipt?.resumeUnconfirmed == true)

        // RunPod's 409 says the pod is stopped; a failed stop call with an old stopped row says nothing.
        if !refused { await wire.setStopStatus(500) }
        #expect(await rental.stop() == refused)
        #expect(rental.mayBeBilling == !refused)
        withExtendedLifetime(compute) {}
    }
}
