import ConceptCore
@testable import ConceptStudio
import CryptoKit
import Foundation
import Observation
import SwiftUI
import Testing

private struct RenderReadAccount: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer worker-read")
        if request.url?.path == "/api/whoami-v2" {
            return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
        }
        #expect(request.httpMethod == "HEAD" && request.url?.lastPathComponent == "inventory.json")
        return HTTPResponse(status: 200)
    }
}

@Suite("Hugging Face account ownership")
@MainActor
struct HuggingFaceAuthTests {
    @Test func initializationIsIdleAndDisconnectedPublicReadsReturnNil() async throws {
        let store = HuggingFaceTestSecrets(), fixture = HuggingFaceAuthFixture()
        let connection = huggingFaceTestConnection(store, fixture)
        #expect(store.reads.isEmpty)
        #expect(await fixture.requests.isEmpty)
        #expect(try await connection.optionalAccessToken() == nil)
        await #expect(throws: HuggingFaceAuthError.self) { try await connection.accessToken() }
    }

    @Test func publicPKCESignInStoresOneOAuthRecordAndFixedEndpointIdentity() async throws {
        let store = HuggingFaceTestSecrets(["huggingface": "existing-manual"]), fixture = HuggingFaceAuthFixture()
        let connection = huggingFaceTestConnection(store, fixture)
        #expect(await connection.signIn())
        #expect(connection.isConnected && connection.status.usesOAuth)
        #expect(connection.username == "fixture-user")
        #expect(store.values["huggingface"] == "existing-manual")
        let encoded = try #require(store.values[HuggingFaceGrant.person.account])
        let saved = try JSONDecoder().decode(HuggingFaceOAuthRecord.self, from: Data(encoded.utf8))
        #expect(saved.tokens?.accessToken == "fresh-access")
        #expect(saved.tokens?.refreshToken == "fresh-refresh")
        #expect(saved.tokens?.expiresAt == huggingFaceTestNow.addingTimeInterval(3600))
        let browser = try #require(await fixture.browserURLs.first)
        let query = try Dictionary(uniqueKeysWithValues: #require(URLComponents(
            url: browser,
            resolvingAgainstBaseURL: false
        )?
            .queryItems?.map { ($0.name, $0.value!) }))
        #expect(query["client_id"] == "fixture-public-client")
        #expect(try Set(#require(query["scope"]?.split(separator: " ").map(String.init))) ==
            Set(HuggingFaceGrant.person.scopes))
        #expect(query["code_challenge_method"] == "S256")
        let request = try #require(await fixture.requests.first)
        let fields = Self.fields(request)
        #expect(fields["client_secret"] == nil)
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        #expect(fields["redirect_uri"] == "http://127.0.0.1:14555/auth/callback")
        #expect(try query["code_challenge"] == ChatGPTAuth
            .encode(Data(SHA256.hash(data: Data(#require(fields["code_verifier"]?.utf8))))))
        #expect(await fixture.requests.last?.url == HuggingFaceAuthorization.userInfoURL)
        #expect(await fixture.callbackCancelled)
    }

    /// A worker holds this approval, so one that could write or open private files is never kept.
    @Test func theWorkersApprovalCanOnlyRead() async throws {
        let store = HuggingFaceTestSecrets(), fixture = HuggingFaceAuthFixture()
        let session = StudioSession(
            preferences: isolatedPreferences(), huggingFace: huggingFaceTestConnection(store, fixture),
            modelReader: huggingFaceTestConnection(store, fixture, grant: .modelReader),
            secrets: store, computeURL: temporaryTestDirectory().appendingPathComponent("jobs")
        )
        try store.save("hf_pasted", account: session.gpu.renderTokenKey)
        for extra in [" write-repos", " read-repos"] {
            await fixture.configure(scope: "openid profile gated-repos" + extra)
            await session.approveModelReading()
            #expect(!session.modelReader.isConnected && session.modelReader.errorMessage != nil)
        }
        #expect(store.values == [session.gpu.renderTokenKey: "hf_pasted"])
        await fixture.configure(scope: "openid profile gated-repos")
        await session.approveModelReading()
        #expect(session.modelReader.isConnected && !session.huggingFace.isConnected)
        // The token keeps working until the person removes it.
        #expect(session.pastedReadToken == "hf_pasted")
        try session.removePastedReadToken()
        #expect(session.pastedReadToken.isEmpty && session.modelReader.isConnected)
    }

    @Test(arguments: ["denied", "state", "scopes", "redirect", "profile"])
    func failedSignInPreservesOldManualCredential(reason: String) async throws {
        let store = HuggingFaceTestSecrets(["huggingface": "existing-manual"]), fixture = HuggingFaceAuthFixture()
        await fixture.configure(
            tokenStatus: reason == "redirect" ? 302 : 200,
            scope: reason == "scopes" ? "openid profile" : nil,
            deny: reason == "denied", badState: reason == "state", profileStatus: reason == "profile" ? 401 : 200
        )
        let connection = huggingFaceTestConnection(store, fixture)
        #expect(await !connection.signIn())
        #expect(store.values == ["huggingface": "existing-manual"])
        #expect(try await connection.accessToken() == "existing-manual")
        #expect(await fixture.callbackCancelled)
        if reason == "denied" || reason == "state" { #expect(await fixture.requests.isEmpty) }
    }

    @Test(arguments: ["", "{broken", "expired"])
    func storedOAuthAlwaysWinsBeforeMetadataLoads(record: String) async throws {
        let saved = try record == "expired" ? huggingFaceSavedRecord(expired: true, refreshToken: nil) : record
        let store = HuggingFaceTestSecrets(["huggingface": "stale-manual", HuggingFaceGrant.person.account: saved])
        let fixture = HuggingFaceAuthFixture()
        let connection = huggingFaceTestConnection(store, fixture)
        let configuration = try connection.storedTokenConfiguration()
        #expect(configuration.manualToken.isEmpty)
        #expect(configuration.oauthToken != nil)
        #expect(!store.reads.contains("huggingface"))
        await #expect(throws: HuggingFaceAuthError.self) { try #require(try await configuration.oauthToken?()) }
        #expect(await fixture.requests.isEmpty)
        #expect(store.values["huggingface"] == "stale-manual")
    }

    @Test func manualConfigurationIsSynchronousAndDoesNotRefresh() throws {
        let store = HuggingFaceTestSecrets(["huggingface": "manual-token"])
        let connection = huggingFaceTestConnection(store, HuggingFaceAuthFixture())
        let config = try connection.storedTokenConfiguration()
        #expect(config.manualToken == "manual-token")
        #expect(config.oauthToken == nil)
        #expect(store.writes.isEmpty)
    }

    @Test func restoredManualTokenResolvesOnlyForPrivatePublication() async throws {
        let store = HuggingFaceTestSecrets()
        let original = huggingFaceTestConnection(store, HuggingFaceAuthFixture())
        #expect(await original.saveManualToken("saved-manual"))
        let writes = store.writes
        let fixture = HuggingFaceAuthFixture()
        let restored = huggingFaceTestConnection(store, fixture)
        await restored.load()
        #expect(restored.isConnected && restored.username == nil)
        #expect(try await restored.optionalAccessToken() == "saved-manual")
        #expect(await fixture.requests.isEmpty)
        let owner = try #require(try await restored.loadPublishingProfile())
        #expect(try RefPackPublishing.repo(owner: owner).id == "manual-user/conceptstudio-refpacks")
        #expect(restored.username == owner)
        #expect(try await restored.loadPublishingProfile() == owner)
        let calls = await fixture.requests
        #expect(calls.map(\.url?.path) == ["/api/whoami-v2"])
        #expect(calls.first?.value(forHTTPHeaderField: "Authorization") == "Bearer saved-manual")
        #expect(store.writes == writes)
        #expect(store.values == ["huggingface": "saved-manual"])
    }

    @Test func rejectedSavedProfileBlocksPublicationAndCanBeRetried() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HuggingFaceTestSecrets(["huggingface": "manual-secret"])
        let fixture = HuggingFaceAuthFixture()
        await fixture.configure(profileStatus: 403)
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(store, fixture),
            secrets: store, computeURL: root.appendingPathComponent("compute.json")
        )
        session.demoMode = true
        await #expect(throws: StudioError.self) { try await session.refPackPublisher() }
        #expect(await fixture.requests.isEmpty)
        session.demoMode = false
        let refusal = await #expect(throws: StudioError.self) { try await session.refPackPublisher() }
        #expect(refusal?.localizedDescription.contains("replace the Advanced token") == true)
        #expect(refusal?.localizedDescription.contains("manual-secret") == false)
        #expect(session.huggingFace.username == nil)
        await fixture.configure()
        _ = try await session.refPackPublisher()
        #expect(session.huggingFace.username == "manual-user")
        #expect(await fixture.requests.count == 2)
        #expect(store.writes.isEmpty)
    }

    @Test func onlyPendingLocalPacksNeedAPublishingIdentityAtRenderPreflight() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let store = HuggingFaceTestSecrets(["huggingface": "publisher"])
        let fixture = HuggingFaceAuthFixture()
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(store, fixture),
            secrets: store, computeURL: root.appendingPathComponent("compute.json")
        )
        session.gpu.provider = RunPodProvider(key: "fixture", transport: fixture)
        @discardableResult func review(
            pending: Bool, repositories: String = ""
        ) async throws -> StudioSession.HubRenderAccess {
            try await session.preflightHubRender(
                for: .ref2va, hasPendingRefPacks: pending, privateInputs: true, repositories: repositories,
                token: "worker-read", hubTransport: RenderReadAccount()
            )
        }
        try await review(pending: false)
        let readOnly = try await review(pending: true, repositories: "existing/repo")
        #expect(await fixture.requests.isEmpty)
        try await review(pending: true)
        #expect(session.huggingFace.username == "manual-user")
        // A later profile lookup cannot turn read-only reuse into an approved upload.
        #expect(readOnly.publication == nil)
        let missing = await #expect(throws: StudioError.self) {
            try await session.publishRefPacks([], approved: readOnly.publication)
        }
        #expect(missing?.localizedDescription.contains("review the upload") == true)
        #expect(await fixture.requests.count == 1)
        #expect(await fixture.requests.first?.value(forHTTPHeaderField: "Authorization") == "Bearer publisher")
        #expect(session.compute.jobs.records.isEmpty)
    }

    @Test func manualLookupCannotRestoreTheProfileAfterSignOut() async throws {
        let store = HuggingFaceTestSecrets(["huggingface": "manual"])
        let fixture = HuggingFaceAuthFixture()
        let started = AsyncGate(), release = AsyncGate()
        await fixture.holdManualLookup(started: started, release: release)
        let session = huggingFaceTestSession(store, fixture)
        let pending = Task { try await session.loadPublishingProfile() }
        await started.wait()
        try await session.signOut()
        await release.open()
        await #expect(throws: CancellationError.self) { try await pending.value }
        #expect(await session.cachedStatus() == .disconnected)
        #expect(store.values.isEmpty)
    }

    @Test func sharedRefreshRotatesAndPersistsBeforeBothCallersReturn() async throws {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true)])
        let fixture = HuggingFaceAuthFixture()
        await fixture.configure(holdToken: true)
        let session = huggingFaceTestSession(store, fixture)
        let first = Task { try await session.optionalAccessToken() }
        let second = Task { try await session.optionalAccessToken() }
        await fixture.waitForTokenRequest()
        await fixture.releaseToken()
        #expect(try await first.value == "fresh-access")
        #expect(try await second.value == "fresh-access")
        #expect(await fixture.requests.count == 1)
        let record = try Self.record(store)
        #expect(record.tokens?.refreshToken == "fresh-refresh")
        #expect(record.tokens?.expiresAt == huggingFaceTestNow.addingTimeInterval(3600))
        let fields = try Self.fields(#require(await fixture.requests.first))
        #expect(fields == [
            "grant_type": "refresh_token",
            "client_id": "fixture-public-client",
            "refresh_token": "old-refresh",
        ])
    }

    @Test func cancellingOneConsumerDoesNotCancelSharedRotation() async throws {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true)])
        let fixture = HuggingFaceAuthFixture(); await fixture.configure(holdToken: true)
        let session = huggingFaceTestSession(store, fixture)
        let cancelled = Task { try await session.optionalAccessToken() }
        let retained = Task { try await session.optionalAccessToken() }
        await fixture.waitForTokenRequest()
        cancelled.cancel()
        await fixture.releaseToken()
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        #expect(try await retained.value == "fresh-access")
        #expect(await fixture.cancelledRequests == 0)
        #expect(await fixture.requests.count == 1)
    }

    @Test(arguments: [400, 503])
    func refreshFailureNeverFallsBackToManual(status: Int) async throws {
        let store = try HuggingFaceTestSecrets([
            HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true), "huggingface": "stale-manual",
        ])
        let fixture = HuggingFaceAuthFixture()
        await fixture.configure(
            tokenStatus: status,
            tokenError: status == 400 ? "invalid_grant" : "temporarily_unavailable"
        )
        let connection = huggingFaceTestConnection(store, fixture)
        await #expect(throws: HuggingFaceAuthError.self) { try await connection.optionalAccessToken() }
        #expect(connection.status.usesOAuth)
        #expect(connection.status.needsSignIn == (status == 400))
        #expect(try (Self.record(store).tokens == nil) == (status == 400))
        #expect(store.values["huggingface"] == "stale-manual")
        #expect(!store.reads.contains("huggingface"))
    }

    @Test func refreshRetainsOmittedRefreshTokenAndDoesNotInventExpiry() async throws {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true)])
        let fixture = HuggingFaceAuthFixture(); await fixture.configure(rotateRefresh: false, expiresIn: nil)
        let connection = huggingFaceTestConnection(store, fixture)
        #expect(try await connection.accessToken() == "fresh-access")
        let record = try Self.record(store)
        #expect(record.tokens?.refreshToken == "old-refresh")
        #expect(record.tokens?.expiresAt == nil)
    }

    @Test func failedRotationPersistenceDoesNotReleaseNewToken() async throws {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true)])
        store.rejectWrites(to: HuggingFaceGrant.person.account)
        let connection = huggingFaceTestConnection(store, HuggingFaceAuthFixture())
        await #expect(throws: StudioError.self) { try await connection.accessToken() }
        #expect(connection.status.needsSignIn)
        await #expect(throws: HuggingFaceAuthError.self) { try await connection.accessToken() }
        #expect(try Self.record(store).tokens?.accessToken == "old-access")
    }

    @Test func signOutDrainsLateRefreshAndRemovesManualFirst() async throws {
        let store = try HuggingFaceTestSecrets([
            HuggingFaceGrant.person.account: huggingFaceSavedRecord(expired: true), "huggingface": "stale-manual",
        ])
        let fixture = HuggingFaceAuthFixture(); await fixture.configure(holdToken: true)
        let session = huggingFaceTestSession(store, fixture)
        let refreshing = Task { try await session.optionalAccessToken() }
        await fixture.waitForTokenRequest()
        let signingOut = Task { try await session.signOut() }
        await fixture.waitForRequestCancellation()
        await fixture.releaseToken()
        try await signingOut.value
        await #expect(throws: CancellationError.self) { try await refreshing.value }
        #expect(store.values.isEmpty)
        #expect(store.writes == ["huggingface", HuggingFaceGrant.person.account])
        #expect(try await session.optionalAccessToken() == nil)
    }

    @Test(arguments: ["signout", "manual"])
    func lateSignInCannotRestoreCredentialsAfterExplicitChange(change: String) async throws {
        let store = HuggingFaceTestSecrets(["huggingface": "old-manual"]), fixture = HuggingFaceAuthFixture()
        await fixture.configure(holdToken: true)
        let session = huggingFaceTestSession(store, fixture)
        let signingIn = Task { try await session.signIn() }
        await fixture.waitForTokenRequest()
        if change == "signout" { try await session.signOut() } else { try await session.saveManualToken("replacement") }
        await fixture.releaseToken()
        await #expect(throws: CancellationError.self) { try await signingIn.value }
        #expect(store.values[HuggingFaceGrant.person.account] == nil)
        #expect(store.values["huggingface"] == (change == "manual" ? "replacement" : nil))
    }

    @Test(arguments: ["huggingface", "huggingface.oauth"])
    func failedSignOutDoesNotExposeOldManualCredential(failedAccount: String) async throws {
        let store = try HuggingFaceTestSecrets([
            HuggingFaceGrant.person.account: huggingFaceSavedRecord(), "huggingface": "stale-manual",
        ])
        store.rejectWrites(to: failedAccount)
        let connection = huggingFaceTestConnection(store, HuggingFaceAuthFixture())
        await connection.load()
        #expect(await !connection.signOut())
        #expect(connection.status.usesOAuth)
        await #expect(throws: HuggingFaceAuthError.self) { try await connection.accessToken() }
        #expect(store.values[HuggingFaceGrant.person.account] != nil)
        #expect((store.values["huggingface"] != nil) == (failedAccount == "huggingface"))
    }

    @Test func failedOAuthRemovalDuringManualSwitchKeepsOAuthSelected() async throws {
        let store = try HuggingFaceTestSecrets([HuggingFaceGrant.person.account: huggingFaceSavedRecord()])
        store.rejectWrites(to: HuggingFaceGrant.person.account)
        let connection = huggingFaceTestConnection(store, HuggingFaceAuthFixture())
        #expect(await !connection.saveManualToken("replacement"))
        #expect(connection.status.usesOAuth)
        #expect(try await connection.accessToken() == "old-access")
        #expect(store.values["huggingface"] == "replacement")
    }

    @Test func cancellationClosesPendingBrowserCallbackWithoutChangingAccount() async {
        let store = HuggingFaceTestSecrets(["huggingface": "existing"]), fixture = HuggingFaceAuthFixture()
        await fixture.configure(holdCallback: true)
        let connection = huggingFaceTestConnection(store, fixture)
        let signingIn = Task { await connection.signIn() }
        await fixture.waitForBrowser()
        await connection.cancelAndWait()
        #expect(await !signingIn.value)
        #expect(await fixture.callbackCancelled)
        #expect(await fixture.requests.isEmpty)
        #expect(store.values == ["huggingface": "existing"])
        #expect(connection.errorMessage == nil)
    }

    @Test(arguments: ["origin", "port", "path", "state", "duplicate", "empty", "fragment"])
    func callbackRefusesMismatchedOrAmbiguousInput(problem: String) throws {
        let attempt =
            try HuggingFaceAuthorization(
                redirectURI: #require(URL(string: "http://127.0.0.1:14555/auth/callback")), scopes: ["openid"]
            )
        var parts = try #require(URLComponents(string: "http://127.0.0.1:14555/auth/callback"))
        parts.queryItems = [
            URLQueryItem(name: "state", value: attempt.state),
            URLQueryItem(name: "code", value: "code"),
        ]
        switch problem {
        case "origin": parts.host = "example.invalid"
        case "port": parts.port = 9999
        case "path": parts.path = "/wrong"
        case "state": parts.queryItems?[0].value = "wrong"
        case "duplicate": parts.queryItems?.append(URLQueryItem(name: "state", value: attempt.state))
        case "empty": parts.queryItems?[1].value = ""
        case "fragment": parts.fragment = "unexpected"
        default: break
        }
        #expect(throws: HuggingFaceAuthError.self) { try attempt.exchangeRequest(callback: #require(parts.url)) }
    }

    private static func fields(_ request: URLRequest) -> [String: String] {
        let encoded = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
        return Dictionary(uniqueKeysWithValues: URLComponents(string: "https://fixture.invalid/?" + encoded)!
            .queryItems!.map { ($0.name, $0.value!) })
    }

    private static func record(_ store: HuggingFaceTestSecrets) throws -> HuggingFaceOAuthRecord {
        let text = try #require(store.values[HuggingFaceGrant.person.account])
        return try JSONDecoder().decode(HuggingFaceOAuthRecord.self, from: Data(text.utf8))
    }
}

extension HuggingFaceAuthTests {
    /// Start checking the SwiftUI presentation only after the held response reaches the connection.
    private func resolvePublisher(_ connection: HuggingFaceConnection, releasing response: AsyncGate) async throws {
        let finished = AsyncGate()
        _ = withObservationTracking { connection.isBusy } onChange: { Task { await finished.open() } }
        await response.open()
        await finished.wait()
        try #require(!connection.isBusy && connection.username == "manual-user")
    }

    @Test func reviewManualRefPackBeforeUploadingOrCancelWithoutSendingIt() async throws {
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
        let build = try writeTestRefPackBuild(
            in: root, slug: "artist", name: "Artist", role: .character, includeAudio: true
        )
        let receipt = build.buildDirectory.appendingPathComponent("receipt.json")
        let original = try Data(contentsOf: receipt)
        let requested = AsyncGate(), response = AsyncGate()
        await fixture.holdManualLookup(started: requested, release: response)
        let row = ShotControls(content: RefPackHubRow(session: session, asset: build))
        defer { row.close() }
        try await row.requireText("Publish to Hub")
        #expect(await fixture.requests.isEmpty)
        #expect(!row.containsText("Upload RefPack"))
        try #require(row.find("Publish to Hub", control: true)?.isAccessibilityEnabled?() == true)
        try await row.press("Publish to Hub")
        await requested.wait()
        #expect(session.huggingFace.isBusy && !row.containsText("Upload RefPack"))
        try await resolvePublisher(session.huggingFace, releasing: response)
        try await row.requireText("datasets/manual-user/conceptstudio-refpacks")
        let bytes = build.receipt.artifacts.reduce(0) { $0 + $1.sizeBytes }
        try await row.requireText("Artist · \(bytes.formatted()) bytes")
        try await row.requireText("Private Hugging Face dataset")
        try await row.requireText("The encoded reference pictures and audio may contain recognisable faces and voices.")
        try await row.requireText("Upload RefPack")
        try await row.press("Cancel")
        try await row.requireText("Publish to Hub")
        #expect(!row.containsText("Upload RefPack"))
        #expect(try Data(contentsOf: receipt) == original)
        #expect(session.message.isEmpty)
        #expect(await fixture.requests.map(\.url?.path) == ["/api/whoami-v2"])
        try await row.press("Publish to Hub")
        try await row.requireText("Upload RefPack")
        #expect(await fixture.requests.count == 1)
        #expect(await session.huggingFace.signIn())
        try await row.requireText("Publish to Hub")
        #expect(!row.containsText("Upload RefPack"))
        let blocked = await #expect(throws: StudioError.self) {
            try await session.publishRefPacks([], approved: .init(owner: "manual-user", files: []))
        }
        #expect(blocked?.localizedDescription.contains("account changed") == true)
    }

    @Test func manualRefPackHasNoGrantInDemoOrWithoutASavedAccount() async throws {
        let prefs = IsolatedDefaults()
        defer { prefs.remove() }
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let secrets = HuggingFaceTestSecrets()
        let fixture = HuggingFaceAuthFixture()
        let session = StudioSession(
            preferences: prefs.defaults, huggingFace: huggingFaceTestConnection(secrets, fixture),
            secrets: secrets, computeURL: root.appendingPathComponent("compute.json")
        )
        session.demoMode = true
        let reads = secrets.reads
        let build = try writeTestRefPackBuild(in: root, slug: "artist", name: "Artist", role: .character)
        let row = ShotControls(content: RefPackHubRow(session: session, asset: build))
        defer { row.close() }
        try await row.requireText("Publish to Hub")
        #expect(row.find("Publish to Hub", control: true)?.isAccessibilityEnabled?() == false)
        #expect(secrets.reads == reads)
        session.demoMode = false
        try #require(await eventually {
            row.find("Publish to Hub", control: true)?.isAccessibilityEnabled?() == true
        })
        let refused = AsyncGate()
        _ = withObservationTracking { session.errorMessage } onChange: { Task { await refused.open() } }
        try await row.press("Publish to Hub")
        await refused.wait()
        try #require(session.errorMessage?.contains("Sign in to Hugging Face in Settings") == true)
        #expect(!row.containsText("Upload RefPack"))
        #expect(await fixture.requests.isEmpty)
    }

    @Test func openingRenderWithLocalRefPackRestoresTheManualPublisher() async throws {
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
        session.gpu.provider = RunPodProvider(key: "fixture", transport: fixture)
        await session.huggingFace.load()
        #expect(session.huggingFace.isConnected && session.huggingFace.username == nil)
        var project = try ProductionProject.create(at: root)
        let asset = project.newAsset(name: "Artist", role: .character)
        try project.storeAsset(asset)
        let build = try writeTestRefPackBuild(in: root, slug: asset.slug, name: asset.name, role: .character)
        let route = ShotRoute(slug: asset.slug, method: .refpack, buildID: build.buildDirectory.lastPathComponent)
        var submitted: RefPackPublishing.Review?
        let requested = AsyncGate(), response = AsyncGate()
        await fixture.holdManualLookup(started: requested, release: response)
        try secrets.save("worker-read", account: session.gpu.renderTokenKey)
        let sheet = ShotControls(content: ServerlessRenderSheet(
            session: session, project: project, draft: ShotPlan(routes: [route]), renderRepos: .constant(""),
            transport: FilmAccountFixture(), onCancel: {}, onSubmit: { offer, _ in submitted = offer.publication }
        ))
        defer { sheet.close() }
        try await sheet.requireText("Render one take")
        await requested.wait()
        #expect(sheet.find("Render one take", control: true)?.isAccessibilityEnabled?() == false)
        try await resolvePublisher(session.huggingFace, releasing: response)
        try #require(await eventually {
            session.huggingFace.username == "manual-user" &&
                sheet.find("Render one take", control: true)?.isAccessibilityEnabled?() == true
        })
        // A new voice on disk is not part of the offer that was drawn.
        let changed = try writeTestRefPackBuild(
            in: root, slug: asset.slug, name: asset.name, role: .character, includeAudio: true
        )
        try await sheet.press("Render one take")
        let shown = try #require(submitted)
        try #require(shown.owner == "manual-user" && shown.files == RefPackPublishing.pending(build))
        let refusal = await #expect(throws: StudioError.self) {
            try await session.publishRefPacks([(changed, RefPackPublishing.pending(changed))], approved: shown)
        }
        #expect(refusal?.localizedDescription.contains("review the upload") == true)
        #expect(await fixture.requests.count == 1)
        #expect(session.compute.jobs.records.isEmpty)
    }
}
