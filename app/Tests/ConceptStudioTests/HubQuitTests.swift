import AppKit
@testable import ConceptStudio
import Foundation
import Testing

@MainActor
@Suite("Quitting while only Hugging Face work is running")
struct HubQuitTests {
    /// Quit while a hand-started upload is all that is running.
    @Test func quittingDuringARefPackUploadAsksThenCancelsIt() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = try HuggingFaceTestSecrets([
            HuggingFaceSession.oauthAccount: huggingFaceSavedRecord(expired: true),
        ])
        let fixture = HuggingFaceAuthFixture()
        await fixture.configure(holdToken: true)
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(secrets, fixture),
            secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        await session.huggingFace.load()
        let build = try writeTestRefPackBuild(in: root, slug: "artist", name: "Artist", role: .character)
        let receipt = build.buildDirectory.appendingPathComponent("receipt.json")
        let original = try Data(contentsOf: receipt)
        let row = ShotControls(content: RefPackHubRow(session: session, asset: build))
        defer { row.close() }
        #expect(!session.needsCloseConfirmation)
        try await row.press("Publish to Hub")
        try await row.press("Upload RefPack")
        // The upload is now waiting for its access token, before anything has left the Mac.
        await fixture.waitForTokenRequest()
        #expect(session.needsCloseConfirmation)

        let stay = Task { await session.decideClose(.quit) }
        try #require(await eventually { session.pendingPrompt != nil })
        try session.answer(#require(session.pendingPrompt), .cancel)
        #expect(await stay.value == nil)
        #expect(session.busy)

        let leave = Task { await session.decideClose(.quit) }
        try #require(await eventually { session.pendingPrompt != nil })
        try session.answer(#require(session.pendingPrompt), .confirm)
        let decision = try #require(await leave.value)
        let leaving = Task { await session.carryOut(decision) }
        // The app waits for the cancelled request to settle before it closes.
        await fixture.waitForRequestCancellation()
        #expect(session.busy)
        await fixture.releaseToken()
        #expect(await leaving.value)
        #expect(!session.busy && !session.needsCloseConfirmation)
        #expect(try Data(contentsOf: receipt) == original)
        // The upload can be started again.
        try await row.requireText("Publish to Hub")
    }

    @Test func closingAsksWhileHuggingFaceSignInIsWaiting() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = HuggingFaceTestSecrets()
        let fixture = HuggingFaceAuthFixture()
        await fixture.configure(holdCallback: true)
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(secrets, fixture),
            secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        let signIn = Task { await session.connectHuggingFace() }
        try #require(await eventually { session.huggingFace.isBusy })
        #expect(session.needsCloseConfirmation)
        let close = Task { await session.decideClose(.quit) }
        try #require(await eventually { session.pendingPrompt != nil })
        try session.answer(#require(session.pendingPrompt), .confirm)
        let decision = try #require(await close.value)
        #expect(await session.carryOut(decision))
        await signIn.value
        #expect(!session.huggingFace.isBusy && !session.huggingFace.isConnected)
    }

    /// One Hub request, nothing else running: staying keeps it going, and once it finishes quitting is immediate.
    @Test func stayingLeavesTheHubRequestRunningAndQuittingIsFreeOnceItFinishes() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = HuggingFaceTestSecrets(["huggingface": "publisher"])
        let fixture = HuggingFaceAuthFixture()
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(secrets, fixture),
            secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        await session.huggingFace.load()
        let delegate = StudioAppDelegate()
        delegate.attach(session)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
        let requested = AsyncGate(), response = AsyncGate()
        await fixture.holdManualLookup(started: requested, release: response)
        let lookup = Task { try await session.refPackPublisher() }
        await requested.wait()

        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateCancel)
        try #require(await eventually { session.pendingPrompt != nil })
        try session.answer(#require(session.pendingPrompt), .cancel)
        #expect(session.huggingFace.isBusy)
        await response.open()
        #expect(try await lookup.value == "manual-user")
        #expect(await fixture.cancelledRequests == 0)
        #expect(await fixture.requests.count == 1)
        #expect(delegate.applicationShouldTerminate(NSApplication.shared) == .terminateNow)
    }
}
