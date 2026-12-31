import AppKit
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI
import Testing

private actor CleanAccountTransport: HTTPTransport {
    private(set) var requests: [(method: String, url: String)] = []
    private let handler: @Sendable (URLRequest) -> HTTPResponse

    init(handler: @escaping @Sendable (URLRequest) -> HTTPResponse) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append((request.httpMethod ?? "GET", request.url?.absoluteString ?? ""))
        return handler(request)
    }
}

struct FilmAccountFixture: HTTPTransport {
    var inventory = 200

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        switch request.url?.path {
        case "/v2/pods": return HTTPResponse(status: 200)
        case "/api/whoami-v2":
            return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
        default:
            #expect(request.httpMethod == "HEAD" && request.url?.lastPathComponent == "inventory.json")
            return HTTPResponse(status: inventory)
        }
    }
}

private struct NeverCalledTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        Issue.record("Unexpected network request: \(request.url?.absoluteString ?? "nil")")
        return HTTPResponse(status: 500, body: Data())
    }
}

@Suite("C1 clean-account walkthrough", .serialized)
@MainActor
struct CleanAccountWalkthroughTests {
    // MARK: - Training

    @Test func trainingDefaultIdentifiesGatedModelLicenceLinkAndSignInBeforeRental() async throws {
        let root = temporaryTestDirectory("c1-training-default")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = HuggingFaceTestSecrets()
        let authFixture = HuggingFaceAuthFixture()
        let session = StudioSession(
            preferences: preferences.defaults,
            huggingFace: huggingFaceTestConnection(secrets, authFixture),
            secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.gpuKeysLoadedFor = session.gpu
        #expect(session.gpu.baseModel == "black-forest-labs/FLUX.1-dev")
        let needed = session.gpu.requiredGPUMemoryGB
        session.gpu.offers = [
            GPUOffer(
                gpuID: "NVIDIA RTX 5090", name: "RTX 5090", memory: needed, price: 0.89, maxCount: 4,
                dataCenters: [.init(id: "US-TX-1", availability: "HIGH")]
            ),
        ]
        #expect(session.gpu.availableOffers.isEmpty)
        #expect(
            session.gpu.gpuChoices.first?.unavailability == GPUUnavailability.gatedModelNeedsHubTokenInSettings(
                model: "FLUX"
            )
        )

        let size = CGSize(width: 960, height: 960)
        let pods = ShotControls(content: GPUJourneyView(session: session, step: .pods), size: size)
        defer { pods.close() }
        try await pods.requireText("Set up training…")
        try await pods.requireText("Choose what to train first")
        session.gpu.pickTrainingModel(session.gpu.baseModel)
        try await pods.requireText("Choose a cloud GPU first")
        let training = ShotControls(content: GPUJourneyView(session: session, step: .training), size: size)
        defer { training.close() }
        try await training.requireText("Set up training…")

        // Exercise the shared sheet separately because ShotControls hosts one view without opening a window.
        var opened: [URL] = []
        let setup = ShotControls(
            content: FilmSetupView(
                session: session, operation: session.gpu.trainingOperation, route: .fl2va,
                transport: FilmAccountFixture()
            ).environment(\.openURL, OpenURLAction { url in
                opened.append(url)
                return .handled
            })
        )
        defer { setup.close() }
        try await setup.press("Hugging Face · Training account")
        try await setup.requireText("Sign in with Hugging Face")
        try await setup.press("Hugging Face · Unlock the training model")
        try await setup.press("Open FLUX.1-dev on Hugging Face")
        let fluxURL = try #require(URL(string: "https://huggingface.co/black-forest-labs/FLUX.1-dev"))
        #expect(opened == [fluxURL])
        session.gpu.hubToken = "hf_signed_in_no_gate"
        try await setup.requireText("Open FLUX.1-dev on Hugging Face")
    }

    // MARK: - Pod rendering

    @Test(arguments: [404, 403])
    func podRenderingExplainsUnavailableTemplateBeforeSpending(_ templateStatus: Int) async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let transport = CleanAccountTransport { request in
            let path = request.url?.path ?? ""
            if path.contains("/templates/") {
                return HTTPResponse(status: templateStatus, body: Data(#"{"error":"not found"}"#.utf8))
            }
            if path.contains("/catalog/gpus") {
                return HTTPResponse(status: 200, body: Data(#"{"gpus":[]}"#.utf8))
            }
            return HTTPResponse(status: 500, body: Data())
        }
        let rental = CockpitPodRental(
            preferences: preferences.defaults,
            credentials: { "rpa_tester_key" },
            transport: transport
        )
        await rental.refreshOffers()
        #expect(rental.inventory == nil)
        let problem = try #require(rental.problem)
        #expect(problem.contains("H3 Lab pod template is unavailable"))
        #expect(problem.contains("use Render… on the shot page"))
        let requests = await transport.requests
        #expect(requests.allSatisfy { $0.method == "GET" })
    }

    @Test func podRenderingStillReportsInvalidRunPodKeyWhenBothTemplateAndCatalogReturn403() async throws {
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let transport = CleanAccountTransport { _ in
            HTTPResponse(status: 403, body: Data())
        }
        let rental = CockpitPodRental(
            preferences: preferences.defaults,
            credentials: { "rpa_bad_key" },
            transport: transport
        )
        await rental.refreshOffers()
        let problem = try #require(rental.problem)
        #expect(problem.contains("RunPod could not accept your key"))
    }

    // MARK: - Serverless

    @Test func serverlessHubErrorsIdentifyRejectedTokenGatedModelAndMissingRepoPermission() async {
        let rejectedToken = CleanAccountTransport { _ in HTTPResponse(status: 401, body: Data()) }
        let tokenError = await #expect(throws: StudioError.self) {
            try await RenderHub(token: "bad", transport: rejectedToken).access(to: .ref2va, privateInputs: true)
        }
        #expect(tokenError?.localizedDescription.contains("rejected this read token") == true)
        #expect(tokenError?.localizedDescription.contains("Token Settings") == true)

        let missingModelGate = CleanAccountTransport { request in
            if request.url?.path == "/api/whoami-v2" {
                return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
            }
            return HTTPResponse(status: 403, body: Data())
        }
        let modelError = await #expect(throws: StudioError.self) {
            try await RenderHub(token: "hf_read", transport: missingModelGate).access(to: .ref2va, privateInputs: true)
        }
        #expect(modelError?.localizedDescription.contains(H3VideoVariant.repo) == true)
        #expect(modelError?.localizedDescription.contains("gated render model") == true)

        let missingRepoPermission = CleanAccountTransport { _ in HTTPResponse(status: 403, body: Data()) }
        let digest = String(repeating: "a", count: 64)
        let repoError = await #expect(throws: RenderHubUnreadable.self) {
            try await RenderHub(token: "hf_read", transport: missingRepoPermission).resolve(
                [digest],
                repositories: ["datasets/alice/\(RefPackPublishing.repoName)"]
            )
        }
        #expect(repoError?.repo == "alice/\(RefPackPublishing.repoName)")
        #expect(repoError?.localizedDescription.contains("datasets/alice/\(RefPackPublishing.repoName)") == true)
        #expect(repoError?.localizedDescription.contains("read permission") == true)
    }

    private func makeLocalRefPackFixture(
        root: URL, preferences: UserDefaults, secrets: HuggingFaceTestSecrets
    ) throws -> (session: StudioSession, project: ProductionProject, draft: ShotPlan) {
        let session = StudioSession(
            preferences: preferences,
            huggingFace: huggingFaceTestConnection(secrets, HuggingFaceAuthFixture()),
            secrets: secrets,
            computeURL: root.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: root)
        let violet = project.newAsset(name: "Violet", role: .character)
        try project.storeAsset(violet)
        let built = try writeTestRefPackBuild(
            in: root, slug: violet.slug, name: violet.name, role: .character,
            buildID: "v1", includeAudio: true, seedByte: 9
        )
        let draft = ShotPlan(
            writtenShot: "Violet crosses the stone doorway.",
            routes: [ShotRoute(slug: violet.slug, method: .refpack, buildID: built.buildDirectory.lastPathComponent)]
        )
        return (session, project, draft)
    }

    @Test func serverlessSheetBlocksAccidentalSubmitUntilRunPodAndUploadSignInAreReady() async throws {
        let root = temporaryTestDirectory("c1-serverless-sheet-blocked")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let fixture = try makeLocalRefPackFixture(
            root: root, preferences: preferences.defaults, secrets: HuggingFaceTestSecrets()
        )
        var submitted: [String] = []
        var opened: [URL] = []
        let sheetNoAccounts = ShotControls(
            content: ServerlessRenderSheet(
                session: fixture.session,
                project: fixture.project,
                draft: fixture.draft,
                renderRepos: .constant(""),
                transport: FilmAccountFixture(),
                onCancel: {},
                onSubmit: { token, _, _ in submitted.append(token) }
            )
            .environment(\.openURL, OpenURLAction { url in
                opened.append(url)
                return .handled
            }),
            size: CGSize(width: 580, height: 680)
        )
        defer { sheetNoAccounts.close() }
        try await sheetNoAccounts.requireText("Set up filmmaking")
        for item in [FilmSetup.Requirement.runPod, .readToken, .modelAccess, .publishing] {
            try await sheetNoAccounts.requireText(item.title)
        }
        let disabledSubmit = try #require(sheetNoAccounts.find("Render one take", control: true))
        #expect(disabledSubmit.isAccessibilityEnabled?() == false)
        #expect(opened.isEmpty)

        // Even with RunPod configured and a token pasted, missing HF upload sign-in keeps submit disabled.
        fixture.session.gpu.provider = RunPodProvider(key: "rpa_tester", transport: NeverCalledTransport())
        try fixture.session.secrets.save("  hf_read_only  ", account: fixture.session.gpu.renderTokenKey)
        let sheetNoHF = ShotControls(
            content: ServerlessRenderSheet(
                session: fixture.session,
                project: fixture.project,
                draft: fixture.draft,
                renderRepos: .constant(""),
                transport: FilmAccountFixture(),
                onCancel: {},
                onSubmit: { token, _, _ in submitted.append(token) }
            ),
            size: CGSize(width: 580, height: 680)
        )
        defer { sheetNoHF.close() }
        try await sheetNoHF.requireText(FilmSetup.Requirement.publishing.title)
        try await waitUntil { fixture.session.filmSetup(for: .ref2va).states[.modelAccess] == .met }
        let stillDisabled = try #require(sheetNoHF.find("Render one take", control: true))
        #expect(stillDisabled.isAccessibilityEnabled?() == false)
        #expect(submitted.isEmpty)
    }

    @Test func serverlessSheetFirstOpenEnablesSavedTokenAndLoadsSignInWithoutCancelReopen() async throws {
        let root = temporaryTestDirectory("c1-serverless-sheet-first-open")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let secrets = HuggingFaceTestSecrets()
        let runpodKey = "rpa_saved_first_open"
        try secrets.save(runpodKey, account: "runpod")
        // Versions 1.0 to 1.3 filed the token under the RunPod key.
        let renderTokenAccount = "\(H3VideoVariant.secret).\(SavedPod.fingerprint(runpodKey))"
        try secrets.save("  hf_saved_read_token  ", account: renderTokenAccount)
        try secrets.save(huggingFaceSavedRecord(), account: HuggingFaceSession.oauthAccount)

        let fixture = try makeLocalRefPackFixture(root: root, preferences: preferences.defaults, secrets: secrets)
        // Cold launch: neither configureGPU() nor huggingFace.load() has run yet.
        #expect(fixture.session.gpu.provider == nil)
        #expect(!fixture.session.huggingFace.isConnected)

        var submitted: [(token: String, retain: Bool)] = []
        // Another test can close its window before this sheet's first accessibility query.
        let earlier = ShotControls(content: Text("Other window"))
        let sheetReady = ShotControls(
            content: ServerlessRenderSheet(
                session: fixture.session,
                project: fixture.project,
                draft: fixture.draft,
                renderRepos: .constant(""),
                transport: FilmAccountFixture(),
                onCancel: {},
                onSubmit: { token, retain, _ in submitted.append((token, retain)) }
            ),
            size: CGSize(width: 580, height: 680)
        )
        defer { sheetReady.close() }
        earlier.close()
        // Drive the unshown host's first layout so SwiftUI starts the sheet's sign-in task.
        try await waitUntil {
            sheetReady.find("Render one take", control: true)?.isAccessibilityEnabled?() == true
        }
        #expect(fixture.session.huggingFace.username == "fixture-user")
        #expect(containsSubstring("datasets/fixture-user/\(RefPackPublishing.repoName)", in: sheetReady.host))
        #expect(containsSubstring("Violet", in: sheetReady.host))
        #expect(containsSubstring("encoded reference pictures", in: sheetReady.host))
        try await sheetReady.press("Render one take")
        #expect(submitted.first?.token == "hf_saved_read_token")
        #expect(submitted.first?.retain == false)
        try await sheetReady.press("Keep the latent for later refinement")
        try await sheetReady.press("Render one take")
        #expect(submitted.map(\.retain) == [false, true])
        #expect(submitted.last?.token == "hf_saved_read_token")
    }

    @Test func serverlessPreflightFailsBeforeFreezingOrContactingRunPod() async throws {
        let root = temporaryTestDirectory("c1-serverless-preflight")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.gpu.provider = RunPodProvider(key: "rpa_tester", transport: NeverCalledTransport())

        var project = try ProductionProject.create(at: root)
        let violet = project.newAsset(name: "Violet", role: .character)
        try project.storeAsset(violet)
        _ = try writeTestRefPackBuild(in: root, slug: violet.slug, name: violet.name, role: .character)

        // Local-only RefPack without HF sign-in stops before touching Hub or RunPod.
        let signInError = await #expect(throws: StudioError.self) {
            try await session.preflightHubRender(
                for: .ref2va,
                hasPendingRefPacks: true, privateInputs: true,
                repositories: "",
                token: "hf_read",
                hubTransport: NeverCalledTransport()
            )
        }
        #expect(signInError?.localizedDescription.contains("Sign in to Hugging Face in Settings") == true)

        // Inaccessible gated render model fails before freezing or RunPod calls.
        let gatedRefusal = CleanAccountTransport { request in
            if request.url?.path == "/api/whoami-v2" {
                return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
            }
            return HTTPResponse(status: 403, body: Data())
        }
        let modelError = await #expect(throws: StudioError.self) {
            try await session.preflightHubRender(
                for: .fl2va,
                hasPendingRefPacks: false, privateInputs: true,
                repositories: "",
                token: "hf_read",
                hubTransport: gatedRefusal
            )
        }
        #expect(modelError?.localizedDescription.contains(H3VideoVariant.repo) == true)

        // Cold launch with saved HF credentials loads sign-in lazily before checking local RefPack eligibility.
        let coldSecrets = HuggingFaceTestSecrets()
        try coldSecrets.save(huggingFaceSavedRecord(), account: HuggingFaceSession.oauthAccount)
        let coldSession = StudioSession(
            preferences: preferences.defaults,
            huggingFace: huggingFaceTestConnection(coldSecrets, HuggingFaceAuthFixture()),
            secrets: coldSecrets,
            computeURL: root.appendingPathComponent("compute-cold.json")
        )
        coldSession.gpu.provider = RunPodProvider(key: "rpa_tester", transport: NeverCalledTransport())
        #expect(!coldSession.huggingFace.isConnected)
        let readyHub = CleanAccountTransport { request in
            if request.url?.path == "/api/whoami-v2" {
                return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
            }
            return HTTPResponse(status: 200, body: Data())
        }
        try await coldSession.preflightHubRender(
            for: .ref2va,
            hasPendingRefPacks: true, privateInputs: true,
            repositories: "",
            token: "hf_read",
            hubTransport: readyHub
        )
        #expect(coldSession.huggingFace.username == "fixture-user")
    }

    // MARK: - First film (offline read-only fixture)

    @Test func firstFilmFixtureRehearsesSwitchesCamerasAndIdentifiesPaidRenderOffline() async throws {
        let root = temporaryTestDirectory("c1-first-film")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Courtyard")
        scene.shots[0].name = "Wide"
        scene.shots[0].prompt = ShotPrompt(
            text: "Wide view across the wet courtyard.",
            sceneRevision: scene.revision,
            writtenBy: "template"
        )
        var closeUp = scene.shots[0]
        closeUp.id = "shot-closeup"
        closeUp.name = "Close-up"
        closeUp.prompt = ShotPrompt(text: "Close on the lantern.", sceneRevision: scene.revision, writtenBy: "template")
        scene.shots.append(closeUp)
        try ShotsDocumentFile.save(
            .init(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        try project.reloadScenes()
        let savedTake = try await ProductionMovieFixture.deliver(
            in: project, sceneID: scene.id, shotID: scene.shots[0].id, frames: 9
        )
        session.production = project

        // Writable view clearly identifies paid GPU operations in tooltips before clicking.
        session.openScene(scene.id, shotID: scene.shots[0].id)
        let writable = ShotControls(session: session)
        defer { writable.close() }
        try await writable.requireText("Render…")
        let renderButton = try #require(writable.find("Render…", control: true))
        #expect(renderButton.accessibilityHelp?()?.contains("Paid RunPod Serverless") == true)
        // Nothing is rented, so Render opens the review. It queues no take and no pod.
        try await writable.press("Render…")
        #expect(!session.busy && !session.editing && session.workspace != .compute)
        #expect(session.compute.jobs.records.isEmpty)

        // Read-only cleared sample switches shots/cameras and shows saved takes offline with paid actions disabled.
        let sceneFile = project.shotsURL(for: scene.id)
        let attributes = try FileManager.default.attributesOfItem(atPath: sceneFile.path)
        let originalPermissions = try #require(attributes[.posixPermissions])
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: sceneFile.path)
        defer {
            try? FileManager.default.setAttributes(
                [.posixPermissions: originalPermissions], ofItemAtPath: sceneFile.path
            )
        }

        session.sceneStores[scene.id] = nil
        session.openScene(scene.id, shotID: scene.shots[0].id)
        let store = try #require(session.sceneShots)
        try #require(store.isReadOnly)

        // Switch between shots (cameras) offline.
        store.selectShot(closeUp.id)
        #expect(store.currentShot?.id == closeUp.id)
        store.selectShot(scene.shots[0].id)
        #expect(store.currentShot?.id == scene.shots[0].id)

        // Saved take is inspectable and playable offline while Render is disabled.
        session.showShotStep(.takes)
        let readOnly = ShotControls(session: session)
        defer { readOnly.close() }
        try await readOnly.requireText("Take 1")
        let savedMovie = try #require(savedTake.completedMovie)
        let movieURL = try #require(
            ReferenceAssetCatalog.safeRelativeURL(savedMovie.relativePath, base: project.directory)
        )
        #expect(FileManager.default.fileExists(atPath: movieURL.path))
        let disabledRender = try #require(readOnly.find("Render…", control: true))
        #expect(disabledRender.isAccessibilityEnabled?() == false)
    }

    private func containsSubstring(_ needle: String, in root: AnyObject) -> Bool {
        func search(_ element: AnyObject) -> Bool {
            if let label = element.accessibilityLabel?(), label.contains(needle) { return true }
            let value: Any? = element.accessibilityValue?()
            if let text = value as? String, text.contains(needle) { return true }
            for child in element.accessibilityChildren?() ?? [] where search(child as AnyObject) {
                return true
            }
            return false
        }
        return search(root)
    }
}

extension CleanAccountWalkthroughTests {
    @Test(arguments: [true, false])
    func anotherBuildsOriginsCountForUploadConsentAndPreflight(voiceHeld: Bool) async throws {
        let root = temporaryTestDirectory("c1-serverless-reused")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let (session, project, draft) = try makeLocalRefPackFixture(
            root: root, preferences: preferences.defaults, secrets: HuggingFaceTestSecrets()
        )
        session.gpu.provider = RunPodProvider(key: "rpa_tester", transport: NeverCalledTransport())
        let earlier = try writeTestRefPackBuild(
            in: root, slug: "violet", name: "Violet", role: .character,
            buildID: "v0", includeAudio: voiceHeld, seedByte: 9
        )
        let hub = RefPackTestHub()
        _ = try await RefPackPublishing.publish(
            [(earlier, RefPackPublishing.pending(earlier))],
            owner: "artist", client: HubClient(token: "write", transport: hub)
        )
        let selected = try #require(try project.resolvedRefPackSelection(for: draft.routes).records.first)
        #expect(selected.receipt.hubSources == nil)
        let pending = project.refPacksPendingPublication(for: draft.routes)
        try session.secrets.save("hf_read", account: session.gpu.renderTokenKey)
        let sheet = ShotControls(
            content: ServerlessRenderSheet(
                session: session, project: project, draft: draft, renderRepos: .constant(""),
                transport: FilmAccountFixture(), onCancel: {}, onSubmit: { _, _, _ in }
            ),
            size: CGSize(width: 580, height: 680)
        )
        defer { sheet.close() }
        try await sheet.requireText("Render one take")
        let submit = try #require(sheet.find("Render one take", control: true))
        #expect(!session.huggingFace.isConnected)
        try await waitUntil {
            session.filmSetup(for: .ref2va).states[.modelAccess] == .met && submit
                .isAccessibilityEnabled?() == voiceHeld
        }
        #expect(!containsSubstring("encoded reference pictures", in: sheet.host))
        if voiceHeld {
            #expect(pending.isEmpty)
            #expect(!containsSubstring("Only on this Mac", in: sheet.host))
            let ready = CleanAccountTransport { request in
                if request.url?.path == "/api/whoami-v2" {
                    return HTTPResponse(status: 200, body: Data(#"{"auth":{"accessToken":{"role":"read"}}}"#.utf8))
                }
                return HTTPResponse(status: 200, body: Data())
            }
            try await session.preflightHubRender(
                for: .ref2va, hasPendingRefPacks: !pending.isEmpty, privateInputs: true, repositories: "",
                token: "hf_read", hubTransport: ready
            )
        } else {
            let voice = try #require(selected.artifact(for: .refpackAudio))
            #expect(pending.flatMap(\.files).map(\.sha256) == [voice.sha256])
            let size = ByteCountFormatter.string(fromByteCount: Int64(voice.sizeBytes), countStyle: .file)
            #expect(containsSubstring("Only on this Mac (\(size)): Violet (audio, \(size))", in: sheet.host))
        }
    }
}
