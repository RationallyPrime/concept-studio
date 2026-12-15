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
            == [.runPod, .readToken, .modelAccess, .publishing, .prompt])
        #expect(setup.outstanding(for: .take(publish: false, long: false)) == [.runPod, .readToken, .modelAccess])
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
        #expect(session.checkedRenderToken(for: .fl2va) == nil)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: fixture)
        #expect(session.filmSetup(for: .fl2va).outstanding(for: take).isEmpty)
        #expect(session.checkedRenderToken(for: .fl2va) == "hf_reader")
        #expect(session.checkedRenderToken(for: .ref2va) == nil)
        #expect(!session.huggingFace.isConnected)
        #expect(session.filmSetup(for: .fl2va).outstanding(for: .take(publish: true, long: false)) == [.publishing])
        try await session.saveFilmKey("rpa_second", account: "runpod", transport: fixture)
        #expect(session.checkedRenderToken(for: .fl2va) == nil)
        await session.filmAccounts.refresh(session, route: .fl2va, transport: fixture)
        #expect(session.filmSetup(for: .fl2va).outstanding(for: take) == [.readToken, .modelAccess])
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
        var opened: [URL] = []
        let view = ShotControls(
            content: FilmSetupView(session: session, operation: .take(publish: false, long: false), route: .fl2va)
                .environment(\.openURL, OpenURLAction { opened.append($0); return .handled })
        )
        defer { view.close() }
        for item in FilmSetup.Requirement.allCases {
            try await view.requireText(item.title)
        }
        try await view.press(FilmSetup.Requirement.runPod.title)
        try await view.requireText("Sign up for RunPod")
        try await view.press("Create an API key")
        try await view.press(FilmSetup.Requirement.readToken.title)
        try await view.press("Hugging Face tokens")
        try await view.press(FilmSetup.Requirement.modelAccess.title)
        try await view.press("Render model access")
        #expect(opened == [RunPodProvider.apiKeysURL, H3VideoVariant.tokenSettingsURL, H3VideoVariant.modelPageURL])
    }
}
