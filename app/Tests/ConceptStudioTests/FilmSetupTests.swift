import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

@MainActor @Suite("Film account setup")
struct FilmSetupTests {
    @Test func oneSetupServesEveryRouteWithoutGatingManualOrCachedWork() {
        var setup = FilmSetup()
        #expect(setup.outstanding(for: .take(publish: true, long: true))
            == [.runPod, .publishing, .modelAccess, .prompt])
        // Hugging Face enters only for private files or a model it refuses to share without an account.
        #expect(setup.outstanding(for: .take(publish: false, long: false, privateInputs: true))
            == [.runPod, .publishing, .modelAccess])
        setup.modelGate = .open
        setup.states[.modelAccess] = .met
        #expect(setup.outstanding(for: .take(publish: false, long: false)) == [.runPod])
        #expect(setup.outstanding(for: .take(publish: false, long: false, privateInputs: true))
            == [.runPod, .publishing])
        // A token pasted earlier reads private files without a sign-in.
        setup.usesPastedToken = true
        #expect(setup.outstanding(for: .take(publish: false, long: false, privateInputs: true))
            == [.runPod, .readToken])
        setup.usesPastedToken = false
        setup.modelGate = .gated
        #expect(setup.outstanding(for: .refPack(needsWorker: false)).isEmpty)
        #expect(setup.outstanding(for: .refPack(needsWorker: true)) == [.runPod])
        #expect(setup.outstanding(for: .prompt) == [.prompt])
        #expect(setup.outstanding(for: .picture) == [.picture])
        #expect(FilmSetup.needsPublisher(localPacks: true, repositories: ", ,"))
        #expect(!FilmSetup.needsPublisher(localPacks: true, repositories: "artist/pack"))
        #expect(!FilmSetup.needsPublisher(localPacks: false, repositories: ""))
        setup.states[.runPod] = .met
        setup.states[.readToken] = .checking
        setup.states[.modelAccess] = .unknown("Offline")
        #expect(setup.outstanding(for: .take(publish: false, long: false)) == [.readToken, .modelAccess])
    }

    @Test func setupResumesAtTheGateWithoutSharingPublishingCredentialsOrStartingWork() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let secrets = MemorySecretStore()
        func open() -> StudioSession {
            StudioSession(
                preferences: prefs.defaults, secrets: secrets, computeURL: root.appendingPathComponent("jobs")
            )
        }
        let first = open()
        let fixture = FilmAccountFixture()
        try await first.saveFilmKey(" rpa_first ", account: "runpod", transport: fixture)
        try await first.saveFilmKey(" hf_reader ", account: first.gpu.renderTokenKey, transport: fixture)
        let session = open()
        let take = FilmSetup.Operation.take(publish: false, long: false)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: FilmAccountFixture(inventory: 403))
        #expect(session.filmSetup(for: .fl2va).outstanding(for: take) == [.modelAccess])
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: true) == nil)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: fixture)
        #expect(session.filmSetup(for: .fl2va).outstanding(for: take).isEmpty)
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: true) == "hf_reader")
        #expect(session.checkedRenderToken(for: .ref2va, privateInputs: true) == nil)
        #expect(!session.huggingFace.isConnected)
        #expect(session.filmSetup(for: .fl2va).outstanding(for: .take(publish: true, long: false)) == [.publishing])
        try await session.saveFilmKey("rpa_second", account: "runpod", transport: fixture)
        // Another RunPod key keeps the Hugging Face token, but every check runs again.
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: true) == nil)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: fixture)
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: true) == "hf_reader")
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func closingSetupAndCheckingAnotherVariantCannotStrandTheRenderSheet() async throws {
        let session = makeTestSession()
        let wire = FilmAccountFixture()
        try await session.saveFilmKey("rpa_one", account: "runpod", transport: wire)
        try await session.saveFilmKey("hf_reader", account: session.gpu.renderTokenKey, transport: wire)
        let held = HeldInventory()
        let sheet = Task { await session.filmAccounts.refresh(session, route: .ref2va, transport: held) }
        await held.entered.wait()
        sheet.cancel()
        await session.filmAccounts.refresh(session, route: .fl2va, transport: FilmAccountFixture(inventory: 403))
        await held.release.open()
        await sheet.value
        #expect(session.checkedRenderToken(for: .ref2va, privateInputs: true) == "hf_reader")
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: true) == nil)
        try await session.saveFilmKey("hf_other", account: session.gpu.renderTokenKey, transport: wire)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: wire)
        #expect(session.checkedRenderToken(for: .ref2va, privateInputs: true) == nil)
    }

    @Test func aKeylessPromptServerMustPassItsCheckBeforeItIsSaved() async throws {
        let session = makeTestSession()
        session.choosePromptModel(.ownServer, "writer")
        let address = "http://127.0.0.1:8000/v1"
        session.customBaseURL = address
        #expect(session.filmSetup(for: .fl2va).outstanding(for: .prompt) == [.prompt])
        try await session.saveFilmKey("", account: "vllm", server: address, transport: LocalCatalog())
        let restored = makeTestSession(preferences: session.preferences)
        #expect(restored.customBaseURL == address)
        #expect(restored.filmSetup(for: .fl2va).outstanding(for: .prompt).isEmpty)
    }

    @Test func setupRestoresManualPublicationAndOpenRouterAfterRelaunch() async throws {
        let secrets = HuggingFaceTestSecrets()
        let connected = huggingFaceTestConnection(secrets, HuggingFaceAuthFixture())
        #expect(await connected.saveManualToken("saved-manual"))
        try secrets.save("saved-router", account: "openrouter")
        let session = StudioSession(
            preferences: isolatedPreferences(),
            huggingFace: huggingFaceTestConnection(secrets, HuggingFaceAuthFixture()),
            secrets: secrets, computeURL: temporaryTestDirectory().appendingPathComponent("jobs")
        )
        await session.loadFilmConnections(.take(publish: false, long: false), all: true)
        #expect(session.openRouter.isConnected)
        #expect(session.filmSetup(for: .ref2va).states[.publishing] == .met)
        #expect(session.huggingFace.username == "manual-user")
    }

    @Test func returningFromTheProviderRechecksAccessWithoutSubmitting() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = StudioSession(
            preferences: prefs.defaults, secrets: MemorySecretStore(), computeURL: root.appendingPathComponent("jobs")
        )
        let wire = GateTransport()
        try await session.saveFilmKey("rpa_artist", account: "runpod", transport: wire)
        try await session.saveFilmKey("hf_reader", account: session.gpu.renderTokenKey, transport: wire)
        let view = ShotControls(content: FilmSetupView(
            session: session, operation: .take(publish: false, long: false), route: .fl2va, transport: wire
        ))
        defer { view.close() }
        try await view.requireText("Set up filmmaking")
        // Hold the old denial until the check on returning from the provider has succeeded.
        try await waitUntil { wire.holdingDenial }
        wire.grant()
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: NSApp)
        try await waitUntil { view.containsText("Accounts ready") }
        await wire.release.open()
        try await waitUntil { !wire.holdingDenial }
        #expect(session.checkedRenderToken(for: .fl2va, privateInputs: false) == "hf_reader")
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func welcomeShowsEachSetupActionTogetherAndLinksToTheCorrectProvider() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let session = StudioSession(
            preferences: prefs.defaults, secrets: MemorySecretStore(), computeURL: root.appendingPathComponent("jobs")
        )
        let wire = FilmAccountFixture(inventory: 403)
        // The access link needs this answer. On a busy machine it can take longer than a wait for text allows.
        await session.filmAccounts.refresh(session, route: .fl2va, transport: wire)
        var opened: [URL] = []
        let view = ShotControls(
            content: FilmSetupView(
                session: session, operation: .take(publish: false, long: false), route: .fl2va, transport: wire
            )
            .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        )
        defer { view.close() }
        for item in FilmSetup.Requirement.allCases {
            try await view.requireText(item.title)
        }
        try await view.press(FilmSetup.Requirement.runPod.title)
        try await view.press("Sign up for RunPod")
        try await view.press("Create an API key")
        try await view.press(FilmSetup.Requirement.readToken.title)
        try await view.press("Sign up for Hugging Face")
        try await view.requireText("Approve read access")
        try await view.press(FilmSetup.Requirement.modelAccess.title)
        try await view.press("Render model access")
        #expect(opened == [
            RunPodProvider.signUpURL, RunPodProvider.apiKeysURL,
            HuggingFaceAuthorization.signUpURL, ServerlessRenderRoute.fl2va.modelPageURL,
        ])
    }
}

@MainActor private final class GateTransport: HTTPTransport {
    let release = AsyncGate()
    private(set) var holdingDenial = false
    private var status = 403
    func grant() {
        status = 200
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        #expect(request.httpMethod == "GET" || request.httpMethod == "HEAD")
        let inventory = status
        if request.httpMethod == "HEAD", inventory == 403 {
            holdingDenial = true
            await release.wait()
            holdingDenial = false
            #expect(Task.isCancelled)
        }
        return try await FilmAccountFixture(inventory: inventory).send(request)
    }
}

private struct HeldInventory: HTTPTransport {
    let entered = AsyncGate(), release = AsyncGate()

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        if request.httpMethod == "HEAD" {
            await entered.open()
            await release.wait()
            try Task.checkCancellation()
        }
        return try await FilmAccountFixture().send(request)
    }
}

private struct LocalCatalog: HTTPTransport {
    var refusesRedirects = false

    func refusingRedirects(timeout _: TimeInterval?) -> any HTTPTransport {
        LocalCatalog(refusesRedirects: true)
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        #expect(refusesRedirects)
        #expect(request.url?.absoluteString == "http://127.0.0.1:8000/v1/models")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        return HTTPResponse(status: 200, body: Data(#"{"data":[{"id":"writer"}]}"#.utf8))
    }
}
