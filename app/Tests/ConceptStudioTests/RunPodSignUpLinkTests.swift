import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

private struct UnusedHTTPTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        Issue.record("Unexpected network request: \(request.url?.absoluteString ?? "nil")")
        return HTTPResponse(status: 500, body: Data())
    }
}

@Suite("RunPod referral sign-up links", .serialized)
@MainActor
struct RunPodSignUpLinkTests {
    @Test func settingsViewLinksToRunPodSignUpReferralAndAPIKeys() async throws {
        let root = temporaryTestDirectory("runpod-signup-settings")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var opened: [URL] = []
        let controls = ShotControls(
            content: StudioSettingsView(session: session)
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url)
                    return .handled
                }),
            size: CGSize(width: 720, height: 1400)
        )
        defer { controls.close() }

        try await controls.requireText("Sign up for RunPod")
        try await controls.requireText("API key settings")
        try await controls.press("Sign up for RunPod")
        try await controls.press("API key settings")
        #expect(opened == [RunPodProvider.signUpURL, RunPodProvider.apiKeysURL])
    }

    /// Only the saved key can stop work that is still billing.
    @Test(arguments: [false, true])
    func settingsAsksBeforeRemovingTheKeyThatStopsRunningWork(running: Bool) async throws {
        let root = temporaryTestDirectory("runpod-key-in-use")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = MemorySecretStore(["runpod": "rpa_test"])
        let session = StudioSession(
            preferences: preferences.defaults, secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        if running {
            session.cockpitPodRental = try await CockpitRentalLifetimeTests.rent(
                preferences.defaults,
                wire: CockpitRentalWire()
            )
        }
        let controls = ShotControls(
            content: StudioSettingsView(session: session), size: CGSize(width: 720, height: 1400)
        )
        defer { controls.close() }
        #expect(await eventually { controls.find("Remove saved key", control: true, enabled: true) != nil })
        #expect(controls.find("Remove saved key", control: true, enabled: true)?.accessibilityPerformPress?() == true)
        #expect(await eventually(within: 2) { (try? secrets.read("runpod"))?.isEmpty != false } == !running)
    }

    @Test func computeAndCloudGPUPromptForRunPodSignUpOnlyWhenKeyIsMissing() async throws {
        let root = temporaryTestDirectory("runpod-signup-compute")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = MemorySecretStore()
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.gpuKeysLoadedFor = session.gpu

        let computeWithoutKey = ShotControls(
            content: ComputeView(session: session),
            size: CGSize(width: 960, height: 760)
        )
        defer { computeWithoutKey.close() }
        try await computeWithoutKey.requireText("Sign up for RunPod")

        let gpuWithoutKey = ShotControls(
            content: GPUJourneyView(session: session, step: .pods),
            size: CGSize(width: 960, height: 960)
        )
        defer { gpuWithoutKey.close() }
        try await gpuWithoutKey.requireText("Set up training…")
        let setup = ShotControls(
            content: FilmSetupView(
                session: session, operation: session.gpu.trainingOperation, route: .fl2va,
                transport: FilmAccountFixture()
            )
        )
        defer { setup.close() }
        try await setup.press("RunPod · Rent a training GPU")
        try await setup.requireText("Sign up for RunPod")
        try await setup.requireText("Create an API key")

        try secrets.save("rpa_test_key", account: "runpod")
        session.configureGPU()
        #expect(await eventually { !computeWithoutKey.containsText("Sign up for RunPod") })
        #expect(await eventually { !setup.containsText("Sign up for RunPod") })
        try await setup.requireText("Create an API key")
    }

    @Test func demoModeDoesNotShowMissingRunPodPrompt() async throws {
        let root = temporaryTestDirectory("runpod-signup-demo")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.useDemo()
        try #require(await eventually { session.demoMode && session.gpu.demoMode && !session.busy })
        session.gpuKeysLoadedFor = session.gpu

        let computeDemo = ShotControls(
            content: ComputeView(session: session),
            size: CGSize(width: 960, height: 760)
        )
        defer { computeDemo.close() }
        try await computeDemo.requireText("Compute")
        #expect(!computeDemo.containsText("Sign up for RunPod"))
    }

    @Test func rentalOffersRunPodSignUpAndRefPackEditorResumesFilmSetup() async throws {
        let root = temporaryTestDirectory("runpod-signup-sheets")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var opened: [URL] = []
        let rental = CockpitPodRental(
            preferences: preferences.defaults,
            credentials: { "" },
            transport: UnusedHTTPTransport()
        )
        let rentalControls = ShotControls(
            content: CockpitPodRentalSheet(rental: rental, showOffers: true)
                .environment(\.openURL, OpenURLAction { url in
                    opened.append(url)
                    return .handled
                }),
            size: CGSize(width: 560, height: 480)
        )
        defer { rentalControls.close() }
        try await rentalControls.requireText("Sign up for RunPod")
        try await rentalControls.press("Sign up for RunPod")
        #expect(opened == [RunPodProvider.signUpURL])

        var production = try ProductionProject.create(at: root)
        let hall = production.newAsset(name: "Great Hall", role: .location)
        try production.storeAsset(hall)
        session.production = production
        let editorControls = ShotControls(
            content: ProjectReferenceEditor(session: session, directory: root, productionAsset: hall) {},
            size: CGSize(width: 650, height: 590)
        )
        defer { editorControls.close() }
        try await editorControls.requireText("Set up filmmaking")
        #expect(editorControls.find("Set up filmmaking", control: true)?.isAccessibilityEnabled?() == true)
    }
}
