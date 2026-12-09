import AppKit
@testable import ConceptStudio
import Foundation
import Observation
import Testing

@MainActor
struct CockpitRentalLifetimeTests {
    @Test func keepingH3InTheLastWindowAppliesOnlyToOneAutomaticQuitForThatRental() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        let project = temporaryTestDirectory("retained-h3-welcome")
        defer { try? FileManager.default.removeItem(at: project) }
        session.project = try StudioProject.create(at: project)
        session.cockpitPodRental = try await Self.rent(preferences, wire: CockpitRentalWire())
        let promptPresented = AsyncGate()
        withObservationTracking {
            _ = session.pendingPrompt
        } onChange: {
            Task { await promptPresented.open() }
        }
        var keptRental: H3CloseIdentity?
        let closing = Task {
            let decision = await session.decideClose(.closeWindow, onKeepingH3: { keptRental = $0 })
            await promptPresented.open()
            return decision
        }
        defer { closing.cancel() }
        await promptPresented.wait()
        let prompt = try #require(session.pendingPrompt)
        session.answer(prompt, .alternate)
        let decision = try #require(await closing.value)
        #expect(await session.carryOut(decision))
        #expect(session.project == nil && session.hasStoppableCloudWork)
        #expect(keptRental != nil && keptRental == session.h3CloseIdentity)

        session.windowQuitApproval = StudioWindowQuitApproval(keptH3: keptRental)
        #expect(!session.consumeAutomaticWindowQuit())
        session.windowQuitApproval = StudioWindowQuitApproval(keptH3: keptRental, automatic: true)
        #expect(session.consumeAutomaticWindowQuit())
        #expect(!session.consumeAutomaticWindowQuit())

        let (other, otherSuite) = try temporaryPreferences()
        defer { other.removePersistentDomain(forName: otherSuite) }
        session.cockpitPodRental = try await Self.rent(other, wire: CockpitRentalWire())
        session.windowQuitApproval = StudioWindowQuitApproval(keptH3: keptRental, automatic: true)
        #expect(!session.consumeAutomaticWindowQuit())
        #expect(session.windowQuitApproval == nil)
    }

    /// Sparkle sends the host an ordinary quit event. Exercise AppKit's delegate boundary,
    /// including a second request after cancellation (Install and Relaunch can be retried).
    @Test func updateRelaunchCanBeCancelledWithARentalRunning() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        let delegate = StudioAppDelegate()
        delegate.attach(session)
        let rental = try await Self.rent(preferences, wire: CockpitRentalWire())
        session.cockpitPodRental = rental

        for _ in 0 ..< 2 {
            try #require(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
            try #require(await eventually { session.pendingPrompt != nil })
            let prompt = try #require(session.pendingPrompt)
            guard case .stopCockpitPod(purpose: .quit, hourlyRate: _, protection: _) = prompt.kind else {
                Issue.record("The update quit did not ask about the running rental.")
                return
            }
            session.answer(prompt, .cancel)
            #expect(session.pendingPrompt == nil)
            #expect(rental.mayBeBilling)
        }
    }

    @Test func quitFromTheFirstLaunchSheetDoesNotRequireAcceptingTerms() throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let reports = StudioTelemetry(preferences: preferences, transport: nil)
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore(), telemetry: reports)
        let delegate = StudioAppDelegate()
        delegate.attach(session)
        #expect(session.showsBeforeYouStart)

        session.leavingFirstLaunch = true
        #expect(!session.showsBeforeYouStart)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        #expect(!reports.hasAcceptedTerms)
    }

    @Test func cancellingAQuitFromTheFirstLaunchSheetBringsTheSheetBack() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let spy = ReportSpy()
        let reports = StudioTelemetry(preferences: preferences, transport: spy, diagnosticsEnabled: false)
        reports.launch()
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore(), telemetry: reports)
        let delegate = StudioAppDelegate()
        delegate.attach(session)
        session.cockpitPodRental = try await Self.rent(preferences, wire: CockpitRentalWire())

        #expect(session.showsBeforeYouStart)
        session.leavingFirstLaunch = true
        try #require(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try #require(await eventually { session.pendingPrompt != nil })
        #expect(!session.showsBeforeYouStart)
        try session.answer(#require(session.pendingPrompt), .cancel)
        #expect(await eventually { session.showsBeforeYouStart })
        #expect(!reports.hasAcceptedTerms && spy.bodies.isEmpty)
    }

    @Test(arguments: [true, false])
    func globalStopRequestsBothComputersAndReportsH3Failure(acceptsH3Stop: Bool) async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = StudioSession(preferences: preferences, secrets: MemorySecretStore())
        let training = UnreachableAgentTransport(agentAvailable: true)
        session.gpu = makeWorkspace(training, preferences)
        try session.gpu.configure(runpodKey: "training-account", hubToken: "fixture-hub-token", imageName: "test")
        await session.gpu.refreshOffers()
        await session.gpu.rent()
        session.gpu.monitorTask?.cancel()
        await session.gpu.monitorTask?.value
        try #require(session.gpu.hasRunningPod)

        let h3 = CockpitRentalWire()
        let rental = try await Self.rent(preferences, wire: h3)
        session.cockpitPodRental = rental
        await h3.setStopStatus(acceptsH3Stop ? 200 : 503)
        #expect(session.hasStoppableCloudWork)
        await session.stopEverything()
        #expect(await training.stopCalls == 1)
        #expect(!session.gpu.hasRunningPod)
        #expect(rental.mayBeBilling == !acceptsH3Stop)
        #expect(session.hasStoppableCloudWork == !acceptsH3Stop)
        #expect((session.errorMessage?.contains("did not confirm the stop") == true) == !acceptsH3Stop)
    }

    private static func rent(_ preferences: UserDefaults, wire: CockpitRentalWire) async throws -> CockpitPodRental {
        let rental = CockpitPodRentalTests.model(preferences, wire: wire)
        await rental.refreshOffers()
        let offer = try #require(rental.inventory?.offers.first)
        await rental.rent(rental.quote(offer))
        #expect(rental.mayBeBilling)
        return rental
    }
}
