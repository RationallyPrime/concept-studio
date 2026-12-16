import ConceptCore
@testable import ConceptStudio
import Foundation
import Synchronization
import Testing

@MainActor
struct CockpitRentalProtectionTests {
    @Test func h3JobCeilingStopsOnTheMacEvenBeforeAnotherHeartbeat() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let now = Mutex(Date())
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(preferences, wire: wire, clock: { now.withLock { $0 } })
        let session = makeTestSession(preferences: preferences)
        session.cockpitPodRental = rental
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        await rental.rent(rental.quote(offer))
        let podID = try #require(rental.receipt?.id)
        var job = ComputeJob(kind: .render, origin: URL(fileURLWithPath: "/fixture"), state: .running)
        job.podID = podID
        job.ceiling = 0.1
        job.startedAt = now.withLock { $0 }
        session.compute.jobs.restore([job])
        now.withLock { $0.addTimeInterval(600) }
        await rental.refresh()
        #expect(await wire.requests.contains { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods/\(podID)/action" })
        #expect(rental.receipt?.stopped == true)
        #expect(rental.problem?.contains("spending cap") == true)
    }

    @Test func spendingCapStopsAndRequiresMoreBudgetToResume() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(prefs, wire: wire, clock: { clock.withLock { $0 } })
        rental.spendingLimit = 0.5
        await rental.refreshOffers()
        let quote = try #require(rental.inventory?.offers.first)
        await rental.rent(rental.quote(quote))
        #expect(rental.lastGuardStatus?.state == "armed")
        clock.withLock { $0.addTimeInterval(3600) }
        await rental.refresh()
        #expect(rental.receipt?.stopped == true)
        #expect(rental.problem?.contains("spending cap") == true)
        let observed = try #require(rental.receipt?.observedSpendUSD)
        #expect(observed >= 0.5)
        await rental.resume(rental.quote(quote))
        #expect(rental.receipt?.stopped == true)
        #expect(await !(wire.requests).contains { $0.httpMethod == "PATCH" })
        rental.spendingLimit = observed + 5
        await rental.resume(rental.quote(quote))
        #expect(rental.receipt?.protection?.minimumSpentUSD == observed)
        #expect(rental.receipt?.stopped == false)
        let mutations = await wire.requests.filter { $0.httpMethod == "PATCH" || $0.httpMethod == "POST" }
        #expect(mutations.suffix(2).map(\.httpMethod) == ["PATCH", "POST"])
    }

    @Test func approvalIsFrozenAndStopAccountsForTimeBetweenPolls() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(prefs, wire: wire, clock: { clock.withLock { $0 } })
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        rental.spendingLimit = 3
        rental.idleMinutes = 2
        let approved = rental.quote(offer)
        rental.spendingLimit = 99
        rental.idleMinutes = 400
        await rental.rent(approved)
        #expect(rental.receipt?.protection?.spendingLimitUSD == 3)
        #expect(rental.receipt?.protection?.idleMinutes == 2)
        clock.withLock { $0.addTimeInterval(900) }
        #expect(await rental.stop())
        let spent = try #require(rental.receipt?.observedSpendUSD)
        #expect(abs(spent - offer.price / 4) < 0.0001)
        clock.withLock { $0.addTimeInterval(86400) }
        await rental.resume(approved)
        #expect(rental.receipt?.protection?.minimumSpentUSD == spent)
    }

    @Test func stoppingLegacyPodBeforeFirstRefreshKeepsKnownSpend() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let old = CockpitPodRental.Receipt(
            name: "old",
            account: SavedPod.fingerprint("configured-key"),
            gpuID: CockpitPodInventory.compactGPU,
            approvedRate: 1.39,
            id: "exact123"
        )
        try prefs.set(JSONEncoder().encode(old), forKey: "ConceptStudio.cockpitPodRental")
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let wire = CockpitRentalWire()
        await wire.reportStart(now.addingTimeInterval(-1800))
        let rental = CockpitPodRentalTests.model(prefs, wire: wire, clock: { now })
        #expect(await rental.stop())
        let spent = try #require(rental.receipt?.observedSpendUSD)
        #expect(abs(spent - 0.695) < 0.0001)
    }

    @Test func temporaryDownloadsHoldIdleStopButNotTheSpendingCap() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())
        let rental = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire(), clock: { clock.withLock { $0 } })
        let session = makeTestSession(preferences: prefs)
        session.cockpitPodRental = rental
        rental.idleMinutes = 1
        rental.spendingLimit = 0.5
        var receipt = CockpitPodRental.Receipt(
            name: "test", account: SavedPod.fingerprint("configured-key"), gpuID: CockpitPodInventory.compactGPU,
            approvedRate: 1.39, id: "exact123", outputDiskGB: 0
        )
        receipt.guardInstalled = false
        rental.restore(receipt)
        var job = ComputeJob(kind: .render, origin: URL(fileURLWithPath: "/fixture"), state: .collecting)
        job.podID = receipt.id
        job.remoteID = "river-take"
        session.compute.jobs.restore([job])
        await rental.refresh()
        clock.withLock { $0.addTimeInterval(61) }
        await rental.refresh()
        try #require(rental.mayBeBilling)
        session.requestStopEverything()
        try #require(await eventually(within: 2) { session.pendingPrompt != nil })
        let prompt = try #require(session.pendingPrompt)
        #expect(prompt.message.contains("river-take"))
        session.answer(prompt, .cancel)

        let row = Task { await session.stopRecoveredRender(podID: "exact123") }
        try #require(await eventually(within: 2) { session.pendingPrompt != nil })
        let single = try #require(session.pendingPrompt)
        #expect(single.message.contains("river-take"))
        #expect(single.confirmTitle == "Stop H3 Lab")
        session.answer(single, .cancel)
        await row.value
        #expect(rental.mayBeBilling)
        clock.withLock { $0.addTimeInterval(3600) }
        await rental.refresh()
        #expect(rental.receipt?.stopped == true)
        #expect(rental.problem?.contains("spending cap") == true)
        #expect(session.compute.jobs.records.first?.state == .failed)
    }

    @Test func oldReceiptStaysBusyWhileComfyWorksAndStopsAfterObservedIdle() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())
        let busy = Mutex(true)
        let old = CockpitPodRental.Receipt(
            name: "old",
            account: SavedPod.fingerprint("configured-key"),
            gpuID: CockpitPodInventory.compactGPU,
            approvedRate: 1.39,
            id: "exact123"
        )
        try prefs.set(JSONEncoder().encode(old), forKey: "ConceptStudio.cockpitPodRental")
        let rental = CockpitPodRental(
            preferences: prefs,
            credentials: { "configured-key" },
            transport: CockpitRentalWire(),
            clock: { clock.withLock { $0 } },
            queuedWork: { _ in busy.withLock { $0 } },
            isReady: { _ in true }
        )
        rental.idleMinutes = 1
        await rental.refresh()
        clock.withLock { $0.addTimeInterval(120) }
        await rental.refresh()
        #expect(rental.mayBeBilling && rental.receipt?.idleSince == nil)
        busy.withLock { $0 = false }
        await rental.refresh()
        clock.withLock { $0.addTimeInterval(61) }
        await rental.refresh()
        #expect(rental.receipt?.stopped == true && rental.problem?.contains("idle limit") == true)
    }

    @Test func unverifiedBootIsStoppedAtTheStartupDeadline() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())
        let rental = CockpitPodRental(
            preferences: prefs,
            credentials: { "configured-key" },
            transport: CockpitRentalWire(),
            clock: { clock.withLock { $0 } },
            isReady: { _ in false }
        )
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        #expect(rental.mayBeBilling && rental.readyURL == nil)
        clock.withLock { $0.addTimeInterval(CockpitPodRental.guardStartupAllowance + 1) }
        await rental.refresh()
        #expect(!rental.mayBeBilling && rental.problem?.contains("startup grace period") == true)
    }

    @Test func missingPodGuardStopsBeforeRenderCanAttach() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let wire = CockpitRentalWire()
        let rental = CockpitPodRental(
            preferences: prefs,
            credentials: { "configured-key" },
            transport: wire,
            guardStatus: { _, _ in nil },
            isReady: { _ in true }
        )
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        #expect(rental.readyURL == nil && !rental.mayBeBilling)
        #expect(rental.problem?.contains("could not confirm") == true)
    }

    @Test func closeSeesAnApprovedResumeBeforeItsProviderStatusCheckReturns() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: prefs)
        let wire = CockpitRentalWire()
        let rental = CockpitPodRentalTests.model(prefs, wire: wire)
        session.cockpitPodRental = rental
        await rental.refreshOffers()
        let quote = try rental.quote(#require(rental.inventory?.offers.first))
        await rental.rent(quote)
        #expect(await rental.stop())
        await wire.holdNextStatusRead()
        let resuming = Task { await rental.resume(quote) }
        await wire.waitForHeldStatusRead()
        #expect(session.needsCloseConfirmation && session.h3CloseIdentity != nil)
        let closing = Task { await session.decideClose(.closeProject) }
        while session.pendingPrompt == nil {
            await Task.yield()
        }
        let prompt = try #require(session.pendingPrompt)
        #expect(prompt.message.contains("approved start"))
        session.answer(prompt, .cancel)
        #expect(await closing.value == nil)
        await wire.releaseStatusRead()
        await resuming.value
    }

    @Test func projectCloseOffersCancelKeepAndVerifiedStop() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: prefs)
        let model = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire())
        session.cockpitPodRental = model
        await model.refreshOffers()
        try await model.rent(model.quote(#require(model.inventory?.offers.first)))
        for choice in [StudioPromptChoice.cancel, .alternate, .confirm] {
            let closing = Task { await session.decideClose(.closeProject) }
            while session.pendingPrompt == nil {
                await Task.yield()
            }
            let prompt = try #require(session.pendingPrompt)
            #expect(prompt.title.contains("closing the project") && prompt.message.contains("GPU cap"))
            session.answer(prompt, choice)
            if choice == .cancel {
                #expect(await closing.value == nil)
            } else {
                #expect(await closing.value != nil)
            }
            #expect(model.mayBeBilling == (choice != .confirm))
        }
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test func manualServerSelectionWinsDuringAnAutomaticRetry() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let rental = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire())
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        let session = CockpitComfyTestProtocol.session(replies: [.init("starting", status: 503)])
        defer { session.invalidateAndCancel() }
        let project = temporaryTestDirectory("cockpit-select-server")
        defer { try? FileManager.default.removeItem(at: project) }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appending(path: "absent")
        )
        let attaching = Task { await rental.connectWhenReady(run, retryAfter: .milliseconds(200)) }
        while run.problem.isEmpty {
            await Task.yield()
        }
        rental.selectExistingServer("https://other.invalid", for: run)
        attaching.cancel()
        await attaching.value
        let reopened = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire())
        await reopened.refresh()
        await reopened.connectWhenReady(run, retryAfter: .milliseconds(1))
        #expect(run.server == "https://other.invalid" && rental.receipt?.connectOnReady == false)
        #expect(CockpitComfyTestProtocol.script.withLock { $0.requests.count } == 1)
    }

    @Test func automaticallyReconnectsWhenInventoryWasTemporarilyUnavailable() async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let rental = CockpitPodRentalTests.model(prefs, wire: CockpitRentalWire())
        await rental.refreshOffers()
        try await rental.rent(rental.quote(#require(rental.inventory?.offers.first)))
        let info = #"{"MMH3Models":{"input":{"required":{"unet_name":[["pod.safetensors"]]}}}}"#
        let session = CockpitComfyTestProtocol.session(replies: [
            .init("starting", status: 503),
            .init(info),
            .init("[]"),
        ])
        defer { session.invalidateAndCancel() }
        let project = temporaryTestDirectory("cockpit-auto-connect")
        defer { try? FileManager.default.removeItem(at: project) }
        let run = H3CockpitRun(
            project: project,
            preferences: prefs,
            session: session,
            graphURL: project.appending(path: "absent")
        )
        await rental.connectWhenReady(run, retryAfter: .milliseconds(1))
        #expect(run.connectedServer == rental.readyURL?.absoluteString)
        #expect(rental.receipt?.connectOnReady == false)
        let paths = CockpitComfyTestProtocol.script.withLock { $0.requests.map { $0.url?.lastPathComponent } }
        #expect(paths == ["object_info", "object_info", "loras"])
    }
}
