import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

private actor CapturePromptTransport: HTTPStreamingTransport {
    private(set) var requests: [URLRequest] = []
    private var replies: [HTTPResponse]
    private let blockPOST: Bool
    private let failure: (any Error)?
    private let arrived = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))

    init(_ replies: [HTTPResponse] = [], blockPOST: Bool = false, failure: (any Error)? = nil) {
        self.replies = replies
        self.blockPOST = blockPOST
        self.failure = failure
    }

    static func json(_ body: String, status: Int = 200) -> HTTPResponse {
        HTTPResponse(status: status, body: Data(body.utf8))
    }

    static func openAIReply(_ text: String) -> HTTPResponse {
        let escaped = JSONValue.string(text).pythonDumps()
        let body = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","#
            + #""content":[{"type":"output_text","text":\#(escaped)}]}]}"#
        return json(body)
    }

    static func anthropicReply(_ text: String) -> HTTPResponse {
        let escaped = JSONValue.string(text).pythonDumps()
        return json(#"{"content":[{"type":"text","text":\#(escaped)}],"stop_reason":"end_turn"}"#)
    }

    static func chatGPTStreamReply(_ text: String) -> HTTPResponse {
        let escaped = JSONValue.string(text).pythonDumps()
        let response = #"{"status":"completed","output":[{"type":"message","role":"assistant","status":"completed","#
            + #""content":[{"type":"output_text","text":\#(escaped)}]}]}"#
        return json("data: {\"type\":\"response.completed\",\"response\":\(response)}\n\n")
    }

    func waitForRequest() async {
        var iterator = arrived.stream.makeAsyncIterator()
        _ = await iterator.next()
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        requests.append(request)
        arrived.continuation.yield(())
        if blockPOST, request.httpMethod == "POST" {
            try await Task.sleep(for: .seconds(60))
        }
        if let failure { throw failure }
        guard !replies.isEmpty else { throw URLError(.badServerResponse) }
        return replies.removeFirst()
    }

    func stream(_ request: URLRequest) async throws -> HTTPStreamResponse {
        let reply = try await send(request)
        return HTTPStreamResponse(status: reply.status, body: AsyncThrowingStream {
            $0.yield(reply.body)
            $0.finish()
        })
    }
}

@Suite("Prompt provider routing and error handling")
@MainActor
struct PromptRouteTests {
    private static let validH3Reply = """
    {"integrated_multimodal_description":"[Shot 1] The man walks toward the woman.",
     "overall_soundscape":"Footsteps on wood.","non_diegetic_music":"N/A"}
    """
    private static let validBriefReply = """
    {"shot":"TS-02","characters":[{"name":"Woman","frameX":0.35,"show":"waistUp","relation":"behind",
      "piece":"Long table","facing":"toward:Man"}]}
    """

    private func makeInspectorStore() throws -> ShotsStore {
        try ShotsStore(
            catalog: ContentCatalog.bundled(),
            document: ShotsSamples.twoPersonWalk(small: true),
            saveURL: nil
        )
    }

    private func makePlateStore() throws -> ShotsStore {
        try ShotsStore(catalog: ContentCatalog.bundled(), document: ShotsSamples.plateStaging(), saveURL: nil)
    }

    private func makeChatGPT(
        preferences: UserDefaults,
        signedIn: Bool,
        transport: any HTTPStreamingTransport
    ) throws -> ChatGPTAccounts {
        let registration = ChatGPTRegistration(
            clientID: "oaiapp_prompt_route", subject: "user", email: "user@example.invalid",
            tokens: ChatGPTTokens(
                accessToken: "plan-token", refreshToken: "refresh-token", idToken: "id-token",
                scopes: [ChatGPTAuth.directScope], expiresAt: .distantFuture, nonce: "nonce"
            )
        )
        let state = signedIn ? ChatGPTSavedState(hostID: "fixture", registrations: [registration]) : nil
        let credentials = try MemoryChatGPTCredentials(state)
        return ChatGPTAccounts(
            preferences: preferences, transport: transport,
            loadCredentials: { credentials.load() }, saveCredentials: { credentials.save($0) }
        )
    }

    @Test func promptOnlyUserWithoutCaptionerWorksInInspectorAndBlocking() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = CapturePromptTransport([
            CapturePromptTransport.openAIReply(Self.validH3Reply),
            CapturePromptTransport.openAIReply(Self.validBriefReply),
        ])
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "openai-fixture-key"])
        )
        session.endpointKind = ""
        session.modelName = ""
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"
        #expect(session.promptModelRoute == .explicit(kind: "openai", model: "gpt-6.2-sol"))
        #expect(session.hasPromptModel)

        let store = try makeInspectorStore()
        var reportedError: String?
        store.onError = { reportedError = $0 }
        let wrote = await ShotsShotInspector.writePrompt(store: store, session: session, transport: transport)
        #expect(wrote && reportedError == nil)
        #expect(store.currentShot?.prompt?.writtenBy == "gpt-6.2-sol")

        let plateStore = try makePlateStore()
        let sceneID = try #require(plateStore.currentSceneID)
        let outcome = await ShotsBlocking.run(
            text: "TS-02 Woman behind the Long table facing Man.",
            sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: transport
        )
        guard case let .blocked(results) = outcome else {
            Issue.record("Expected blocked outcome, got \(outcome)")
            return
        }
        #expect(results.map(\.shotName) == ["TS-02"])
        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.url?.host() == "api.openai.com" })
    }

    @Test func explicitPromptProviderOverridesDifferentCaptionerInInspectorAndBlocking() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = CapturePromptTransport([
            CapturePromptTransport.openAIReply(Self.validH3Reply),
            CapturePromptTransport.openAIReply(Self.validBriefReply),
        ])
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["anthropic": "caption-key", "openai": "prompt-key"])
        )
        session.endpointKind = "anthropic"
        session.modelName = "caption-claude"
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "prompt-gpt"

        let store = try makeInspectorStore()
        #expect(await ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        let plateStore = try makePlateStore()
        let sceneID = try #require(plateStore.currentSceneID)
        let outcome = await ShotsBlocking.run(
            text: "TS-02 Woman behind the Long table.",
            sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: transport
        )
        guard case .blocked = outcome else { Issue.record("Expected blocked, got \(outcome)"); return }

        let requests = await transport.requests
        #expect(requests.count == 2)
        #expect(requests.allSatisfy { $0.url?.host() == "api.openai.com" })
        for request in requests {
            let body = try JSONValue(parsing: #require(request.httpBody))
            #expect(body.objectValue?["model"] == .string("prompt-gpt"))
        }
    }

    @Test func followCaptioningWorksRefusesBlankModelAndRefusesPodCaptioner() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = CapturePromptTransport([
            CapturePromptTransport.anthropicReply(Self.validH3Reply),
            CapturePromptTransport.anthropicReply(Self.validBriefReply),
        ])
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["anthropic": "caption-key"])
        )
        session.shotPromptProvider = ""
        session.endpointKind = "anthropic"
        session.modelName = "caption-claude"
        #expect(session.promptModelRoute == .followCaptioning(kind: "anthropic", model: "caption-claude"))
        #expect(session.hasPromptModel)

        let store = try makeInspectorStore()
        #expect(await ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(store.currentShot?.prompt?.writtenBy == "caption-claude")

        let plateStore = try makePlateStore()
        let sceneID = try #require(plateStore.currentSceneID)
        guard case .blocked = await ShotsBlocking.run(
            text: "TS-02 Woman behind the Long table.",
            sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: transport
        ) else { Issue.record("Expected follow-captioning blocking to succeed"); return }
        #expect(await transport.requests.map { $0.url?.host() } == ["api.anthropic.com", "api.anthropic.com"])

        // Blank captioning model refuses inference and preserves existing prompt.
        let savedPrompt = try #require(store.currentShot?.prompt)
        session.modelName = "   "
        #expect(!session.hasPromptModel)
        var blankError: String?
        store.onError = { blankError = $0 }
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(blankError?.contains("Prompt model") == true)
        #expect(store.currentShot?.prompt == savedPrompt)

        // Pod captioner under follow-captioning is refused with an actionable message.
        session.endpointKind = "vllm"
        session.modelName = ProviderChoices.defaultSelfHostedModel
        session.usingPodCaptioner = true
        #expect(!session.hasPromptModel)
        await #expect(throws: ShotPromptWriter.Failure.podCaptionerUnsupported) {
            _ = try await session.promptEndpoint(for: .writeShotPrompt, transport: transport)
        }
        var podError: String?
        store.onError = { podError = $0 }
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(podError?.contains("cloud GPU") == true && podError?.contains("Prompt model") == true)
        #expect(store.currentShot?.prompt == savedPrompt)

        // Blocking sheet with pod captioner does not call the model (uses offline BlockingReader instead).
        let beforeRequests = await transport.requests.count
        guard case .blocked = await ShotsBlocking.run(
            text: "TS-03 Woman centred on the Dais, facing the camera.",
            sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: transport
        ) else { Issue.record("Expected offline fallback when pod captioner disables toggle"); return }
        #expect(await transport.requests.count == beforeRequests)
    }

    @Test func explicitChatGPTPromptProviderLoadsBeforeReadingModelAndReportsMissingSignIn() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let models = #"{"models":[{"slug":"plan-first","display_name":"Plan First","visibility":"list"}]}"#
        let transport = CapturePromptTransport([
            CapturePromptTransport.json(models),
            CapturePromptTransport.chatGPTStreamReply(Self.validH3Reply),
        ])
        let chatGPT = try makeChatGPT(preferences: defaults.defaults, signedIn: true, transport: transport)
        let session = makeTestSession(preferences: defaults.defaults, chatGPT: chatGPT)
        session.endpointKind = ""
        session.modelName = ""
        session.shotPromptProvider = "chatgpt"
        session.shotPromptModel = ""
        #expect(session.hasPromptModel)

        let store = try makeInspectorStore()
        var reportedError: String?
        store.onError = { reportedError = $0 }
        #expect(await ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(reportedError == nil && store.currentShot?.prompt?.writtenBy == "plan-first")
        #expect(await transport.requests.compactMap { $0.url?.path } == ["/v1/models", "/v1/responses"])

        // Signed-out ChatGPT throws an actionable error.
        let signedOutDefaults = IsolatedDefaults()
        defer { signedOutDefaults.remove() }
        let signedOutTransport = CapturePromptTransport([])
        let signedOutChatGPT = try makeChatGPT(
            preferences: signedOutDefaults.defaults, signedIn: false, transport: signedOutTransport
        )
        let signedOutSession = makeTestSession(preferences: signedOutDefaults.defaults, chatGPT: signedOutChatGPT)
        signedOutSession.shotPromptProvider = "chatgpt"
        do {
            _ = try await signedOutSession.promptEndpoint(for: .writeShotPrompt, transport: signedOutTransport)
            Issue.record("Expected signed-out ChatGPT to fail")
        } catch let error as ShotPromptWriter.Failure {
            #expect(error.localizedDescription.contains("Sign in with ChatGPT"))
        }

        // Failed ChatGPT model refresh surfaces the HTTP status and redacts secrets in transport errors.
        let httpFailDefaults = IsolatedDefaults()
        defer { httpFailDefaults.remove() }
        let httpFailTransport = CapturePromptTransport([CapturePromptTransport.json("{}", status: 500)])
        let httpFailChatGPT = try makeChatGPT(
            preferences: httpFailDefaults.defaults, signedIn: true, transport: httpFailTransport
        )
        let httpFailSession = makeTestSession(preferences: httpFailDefaults.defaults, chatGPT: httpFailChatGPT)
        httpFailSession.shotPromptProvider = "chatgpt"
        do {
            _ = try await httpFailSession.promptEndpoint(for: .writeShotPrompt, transport: httpFailTransport)
            Issue.record("Expected HTTP 500 ChatGPT refresh to throw")
        } catch let error as ShotPromptWriter.Failure {
            let text = error.localizedDescription
            #expect(text.contains("Could not load ChatGPT models:") && text.contains("HTTP 500"), "\(text)")
        }

        let secretFailDefaults = IsolatedDefaults()
        defer { secretFailDefaults.remove() }
        let secretFailTransport = CapturePromptTransport(failure: StudioError.message(
            #"Upstream rejected Bearer abc+def/ghi== with {"token": "refresh-secret"}"#
        ))
        let secretFailChatGPT = try makeChatGPT(
            preferences: secretFailDefaults.defaults, signedIn: true, transport: secretFailTransport
        )
        let secretFailSession = makeTestSession(preferences: secretFailDefaults.defaults, chatGPT: secretFailChatGPT)
        secretFailSession.shotPromptProvider = "chatgpt"
        do {
            _ = try await secretFailSession.promptEndpoint(for: .writeShotPrompt, transport: secretFailTransport)
            Issue.record("Expected transport failure on ChatGPT refresh to throw")
        } catch let error as ShotPromptWriter.Failure {
            let text = error.localizedDescription
            #expect(text.contains("Could not load ChatGPT models:") && text.contains("[redacted]"), "\(text)")
            #expect(!text.contains("abc+def/ghi==") && !text.contains("refresh-secret"), "\(text)")
        }
    }

    @Test func demoModeRefusesPromptInferenceAndNeverSubstitutesTemplateProse() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let transport = CapturePromptTransport([CapturePromptTransport.openAIReply(Self.validH3Reply)])
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "openai-key"])
        )
        session.demoMode = true
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"
        #expect(!session.hasPromptModel)
        #expect(session.takeRunNamer() == nil)
        await #expect(throws: ShotPromptWriter.Failure.demoMode) {
            _ = try await session.promptEndpoint(for: .writeShotPrompt, transport: transport)
        }

        let store = try makeInspectorStore()
        let shot = try #require(store.currentShot)
        let existing = ShotPrompt(text: "Director's saved draft.", sceneRevision: 0, writtenBy: "user")
        try store.perform(.setPrompt(shot.id, existing))
        var errorMessage: String?
        store.onError = { errorMessage = $0 }
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        #expect(errorMessage?.contains("Demo projects") == true)
        #expect(store.currentShot?.prompt == existing)
        #expect(await transport.requests.isEmpty)
    }
}

extension PromptRouteTests {
    @Test func cancellationPreservesStateAcrossInspectorBlockingWriterAndFreeze() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "openai-key"])
        )
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"

        // Inspector cancellation preserves existing prompt and does not report an error.
        let inspectorTransport = CapturePromptTransport([], blockPOST: true)
        let store = try makeInspectorStore()
        let shot = try #require(store.currentShot)
        let existing = ShotPrompt(text: "Keep me.", sceneRevision: 0, writtenBy: "user")
        try store.perform(.setPrompt(shot.id, existing))
        var reportedError: String?
        store.onError = { reportedError = $0 }
        let inspectorTask = Task { @MainActor in
            await ShotsShotInspector.writePrompt(store: store, session: session, transport: inspectorTransport)
        }
        await inspectorTransport.waitForRequest()
        inspectorTask.cancel()
        #expect(await !inspectorTask.value)
        #expect(reportedError == nil && store.currentShot?.prompt == existing)

        // Blocking cancellation preserves scene untouched.
        let blockingTransport = CapturePromptTransport([], blockPOST: true)
        let plateStore = try makePlateStore()
        let beforeScene = plateStore.document
        let sceneID = try #require(plateStore.currentSceneID)
        let blockingTask = Task { @MainActor in
            await ShotsBlocking.run(
                text: "TS-02 Woman behind the Long table.",
                sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: blockingTransport
            )
        }
        await blockingTransport.waitForRequest()
        blockingTask.cancel()
        #expect(await blockingTask.value == .cancelled)
        #expect(plateStore.document == beforeScene)

        // ShotPromptWriter and ShotPlanFreeze propagate CancellationError cleanly.
        let writerTransport = CapturePromptTransport([], blockPOST: true)
        let writerTask = Task {
            try await ShotPromptWriter.write(
                ShotPromptWriter.Input(scene: "Rain.", beatFrames: [120], windowSeconds: 5),
                using: { try await session.promptEndpoint(for: .writeShotPrompt, transport: writerTransport) },
                waitForDeadline: ShotPromptWriter.neverExpires
            )
        }
        await writerTransport.waitForRequest()
        writerTask.cancel()
        await #expect(throws: CancellationError.self) { _ = try await writerTask.value }

        let root = temporaryTestDirectory("prompt-cancel-freeze")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 24)
        let plan = ShotPlan(writtenShot: "The figure crosses the hall.", requestedSeconds: 24)
        await #expect(throws: CancellationError.self) {
            _ = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled(),
                writePrompts: { _ in throw CancellationError() },
                adapterFolder: { _ in throw CancellationError() }
            )
        }
    }

    @Test func redactionScrubsJSONQuotedCredentialsAndBase64BearerTokens() {
        for sample in [
            #"{"api_key": "my-custom-vllm-secret"}"#,
            #"{"token": "my-custom-vllm-secret"}"#,
            #"x-api-key="my-custom-vllm-secret""#,
            "Invalid Bearer abc+def/ghi==",
        ] {
            let scrubbed = ShotPromptWriter.redact(sample)
            #expect(scrubbed.contains("[redacted]"), "\(scrubbed)")
            #expect(!scrubbed.contains("my-custom-vllm-secret"), "\(scrubbed)")
            #expect(!scrubbed.contains("abc+def/ghi=="), "\(scrubbed)")
            #expect(!scrubbed.contains("+def/ghi=="), "\(scrubbed)")
        }
    }

    @Test func secretsInProviderErrorsAreRedactedAcrossInspectorBlockingWriterAndFreeze() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let leakedSecrets = [
            "sk-proj-SECRET1234567890",
            "rpa_secret12345678",
            "topsecretvalue",
            "abc+def/ghi==",
            "+def/ghi==",
            "my-custom-vllm-secret",
        ]
        let rawBody = #"{"error":{"message":"Rejected sk-proj-SECRET1234567890 with Bearer abc+def/ghi==, "#
            + #"rpa_secret12345678, x-api-key=\"my-custom-vllm-secret\" and x-api-key: topsecretvalue"}}"#
        let transport = CapturePromptTransport(
            Array(repeating: CapturePromptTransport.json(rawBody, status: 401), count: 4)
        )
        let session = makeTestSession(
            preferences: defaults.defaults,
            secrets: MemorySecretStore(["openai": "sk-proj-SECRET1234567890"])
        )
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "gpt-6.2-sol"

        func assertRedacted(_ message: String) {
            #expect(message.contains("[redacted]"), "\(message)")
            #expect(message.contains("HTTP 401"), "\(message)")
            for secret in leakedSecrets {
                #expect(!message.contains(secret), "leaked \(secret) in \(message)")
            }
        }

        // 1. ShotsShotInspector
        let store = try makeInspectorStore()
        var inspectorError: String?
        store.onError = { inspectorError = $0 }
        #expect(await !ShotsShotInspector.writePrompt(store: store, session: session, transport: transport))
        try assertRedacted(#require(inspectorError))

        // 2. ShotsBlocking
        let plateStore = try makePlateStore()
        let beforePlate = plateStore.document
        let sceneID = try #require(plateStore.currentSceneID)
        let blockingOutcome = await ShotsBlocking.run(
            text: "TS-02 Woman behind the Long table.",
            sceneID: sceneID, in: plateStore, session: session, usesModel: true, transport: transport
        )
        guard case let .failed(blockingError) = blockingOutcome else {
            Issue.record("Expected failed blocking outcome, got \(blockingOutcome)")
            return
        }
        assertRedacted(blockingError)
        #expect(plateStore.document == beforePlate)

        // 3. ShotPromptWriter
        do {
            _ = try await ShotPromptWriter.write(
                ShotPromptWriter.Input(scene: "Rain.", beatFrames: [120], windowSeconds: 5),
                using: { try await session.promptEndpoint(for: .writeShotPrompt, transport: transport) },
                waitForDeadline: ShotPromptWriter.neverExpires
            )
            Issue.record("Expected ShotPromptWriter to throw")
        } catch {
            assertRedacted(error.localizedDescription)
        }

        // 4. ShotPlanFreeze on a long take combines guidance with redacted cause.
        let root = temporaryTestDirectory("prompt-redact-freeze")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        var scene = try project.createScene(named: "Hall")
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 24)
        let plan = ShotPlan(writtenShot: "The figure crosses the hall.", requestedSeconds: 24)
        do {
            _ = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled(),
                writePrompts: { input in
                    try await ShotPromptWriter.write(
                        input,
                        using: { try await session.promptEndpoint(for: .writeShotPrompt, transport: transport) },
                        waitForDeadline: ShotPromptWriter.neverExpires
                    )
                },
                adapterFolder: { _ in throw CancellationError() }
            )
            Issue.record("Expected long-take freeze to throw")
        } catch let error as StudioError {
            #expect(error.localizedDescription.contains(ShotPromptWriter.longTakeFailure))
            assertRedacted(error.localizedDescription)
        }
    }

    @Test func writerSelectsTailoredCockpitSkillAndFreezeSuppliesStructuredFacts() async throws {
        let clipNoRefs = try ShotPromptWriter.instructions(for: .init(
            scene: "Hall.", beatFrames: [120], windowSeconds: 5, continuity: .clip
        ))
        #expect(clipNoRefs.contains(#"<skill_file path="SKILL.md">"#))
        #expect(clipNoRefs.contains(#"<skill_file path="references/base-en.txt">"#))
        #expect(!clipNoRefs.contains(#"<skill_file path="references/ref-en.txt">"#))
        #expect(!clipNoRefs.contains(#"<skill_file path="references/pipe-timeline-en.txt, section 6a">"#))

        let longTakeWithRefs = try ShotPromptWriter.instructions(for: .init(
            scene: "Hall.", beatFrames: [288, 288], windowSeconds: 15, continuity: .oneTake,
            references: [.init(role: .character, name: "Violet", tags: ["<Subject 1>", "<Picture 1>"])]
        ))
        #expect(longTakeWithRefs.contains(#"<skill_file path="references/ref-en.txt">"#))
        #expect(longTakeWithRefs.contains(#"<skill_file path="references/pipe-timeline-en.txt, section 6a">"#))

        // Freezing a blocked scene passes structured PromptFacts + style/soundscape/music into the writer.
        let root = temporaryTestDirectory("prompt-structured-facts")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let created = try project.createScene(named: "Blocked")
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.id = created.id
        scene.shots[0].id = created.shots[0].id
        scene.shots[0].dialogue = [DialogueLine(id: "d1", startFrame: 6, text: "Stay close.")]
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: project.shotsURL(for: scene.id)
        )
        project = try ProductionProject.open(at: root)
        var plan = ShotPlan(writtenShot: "The man crosses toward the woman.")
        plan.controls["35.soundscape"] = .string("Wooden floorboards creak.")
        plan.controls["35.music"] = .string("Low strings.")
        var captured: ShotPromptWriter.Input?
        _ = try await project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled(),
            writePrompts: { input in
                captured = input
                return ["integrated_multimodal_description: The man walks toward the woman."]
            },
            adapterFolder: { _ in throw CancellationError() }
        )
        let input = try #require(captured)
        #expect(input.continuity == .clip)
        #expect(input.soundscape == "Wooden floorboards creak.")
        #expect(input.music == "Low strings.")
        #expect(input.facts?.cameraLegs.map(\.move) == [.push])
        #expect(input.facts?.dialogue?.map(\.text) == ["Stay close."])
        #expect(input.message.contains("Shot facts (JSON):"))
        #expect(input.message.contains("Stay close."))
    }
}
