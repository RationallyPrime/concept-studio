import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

actor ShotPromptModelStub: ModelClient {
    nonisolated let requestedModel = "shot-prompt-model"
    let prompts: [String]?
    let opening: String
    let wait: Duration
    private(set) var scene: String?

    init(_ prompts: [String]?, opening: String = "Live-action, cinematic,", wait: Duration = .zero) {
        self.prompts = prompts
        self.opening = opening
        self.wait = wait
    }

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        #expect(instructions.contains("integrated_multimodal_description:"))
        #expect(instructions.contains("Repeat the previous beat's closing sentence word for word"))
        #expect(instructions.contains("Let the references establish appearance"))
        #expect(instructions.contains("emit only the corresponding native labels"))
        #expect(instructions.contains("Name the place by its label"))
        #expect(output.name == "ShotPrompts")
        if case let .text(text) = messages.first?.content.first { scene = text }
        if wait > .zero { try await Task.sleep(for: wait) }
        guard let prompts else { throw URLError(.notConnectedToInternet) }
        return ModelReply(
            text: JSONValue.object([
                "opening": .string(opening), "prompts": .array(prompts.map(JSONValue.string)),
            ]).pythonDumps(),
            servedModel: requestedModel
        )
    }
}

@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: ["on", "off", "failure", "malformed"])
    func shortShotSubmitsWrittenOrAuthoredPrompt(outcome: String) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let scene = try #require(f.project.scenes.first)
        let shot = try #require(scene.shots.first)
        let authored = "The figure crosses the hall."
        let rewritten = "integrated_multimodal_description: The camera tracks the figure across the hall."
        let reply: [String]? = switch outcome {
        case "failure": nil
        case "malformed": ["integrated_multimodal_description:\n\noverall_soundscape: Footsteps."]
        default: [rewritten]
        }
        let model = ShotPromptModelStub(reply)
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = makeTestSession(preferences: defaults.defaults)
        #expect(session.rewriteShortShotPrompts)
        if outcome == "off" { session.rewriteShortShotPrompts = false }
        let plan = ShotPlan(writtenShot: authored, fixedSeed: 123)
        let writer = session.shotPromptWriter(
            for: plan.recipe(for: shot),
            waitForDeadline: ShotPromptWriter.neverExpires
        ) {
            #expect(session.message == "Writing shot prompts…")
            return ResolvedEndpoint(client: model)
        }
        let take = try await f.project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), writePrompts: writer
        ) { _ in throw CancellationError() }
        #expect(take.submittedPrompt == nil)
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#),
            f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let post = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: post).objectValue?["prompt"]?.objectValue)
        let raw = try #require(H3CockpitGraph.Draft(nodes).input("35", "shots_json")?.stringValue)
        let expected = outcome == "on" ? rewritten : authored
        #expect(try JSONValue(parsing: raw).arrayValue?.first?.objectValue?["text"]?.stringValue == expected)
        #expect(nodes["127"] == nil)
        #expect(take.request.branches.contains(.manualPrompts))
        let saved = try f.read(take)
        #expect(saved.submittedPrompt == expected)
        var resolved = saved
        resolved.execution.resolvedClip = ["prompt": .string("Style: film. " + expected)]
        #expect(resolved.submittedPrompt == "Style: film. " + expected)
        #expect(saved.request.promptRewriteFailed == (outcome == "off" ? nil : outcome != "on"))
        #expect(saved.request.reviewedPrompt == authored)
        let message = await model.scene
        if outcome == "off" {
            #expect(message == nil)
            let original = try plan.request(for: shot, id: take.id, seed: 123, inputs: [], graph: .bundled())
            // The renderer reopens the receipt before POST, including Codable's graph key ordering.
            let graph = try JSONDecoder().decode(JSONObject.self, from: JSONEncoder().encode(original.graph))
            #expect(post == CockpitComfyClient.body(graph: graph, clientID: take.id))
        } else {
            #expect(message?.hasPrefix("Window count: 1\n- Window 1:") == true)
            #expect(message?.hasSuffix(authored) == true)
        }
    }

    @Test(arguments: [nil, ["Only one beat."]])
    func longShotWithFailedOrIncompleteRewriteNeverQueues(prompts: [String]?) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: 24)
        let shot = scene.shots[0]
        let model = ShotPromptModelStub(prompts)
        let plan = ShotPlan(writtenShot: "The figure crosses the hall.", requestedSeconds: 24)
        let wire = CockpitComfyTestProtocol.session(replies: [])
        defer { wire.invalidateAndCancel() }
        await #expect(throws: StudioError.self) {
            do {
                let take = try await f.project.freezeTake(
                    scene: scene, shot: shot, plan: plan, catalog: .bundled(),
                    writePrompts: { input in try await ShotPromptWriter.write(
                        input, using: { .init(client: model) }, waitForDeadline: ShotPromptWriter.neverExpires
                    ) },
                    adapterFolder: { _ in throw CancellationError() }
                )
                try f.admit(take)
                try await f.renderer(wire).submit(take, rental: nil, approve: {})
            } catch {
                #expect(error.localizedDescription == ShotPromptWriter.longTakeFailure)
                throw error
            }
        }
        #expect(await model.scene != nil)
        #expect(f.jobs.records.isEmpty)
        #expect(try f.project.takes(sceneID: scene.id, shotID: shot.id).isEmpty)
        let requests = CockpitComfyTestProtocol.script.withLock { $0.requests }
        #expect(requests.isEmpty)
    }

    @Test func readOnlySceneDoesNotSendItsPrompt() async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let scene = try #require(f.project.scenes.first)
        let shot = try #require(scene.shots.first)
        let model = ShotPromptModelStub(["integrated_multimodal_description: The figure crosses the hall."])
        let plan = ShotPlan(writtenShot: "The figure crosses the hall.")
        let document = f.project.shotsURL(for: scene.id)
        try FileManager.default.setAttributes([.posixPermissions: 0o444], ofItemAtPath: document.path)
        #expect(!f.project.isSceneWritable(scene.id))

        await #expect(throws: StudioError.self) {
            _ = try await f.project.freezeTake(
                scene: scene, shot: shot, plan: plan, catalog: .bundled(),
                writePrompts: { input in try await ShotPromptWriter.write(
                    input, using: { .init(client: model) }, waitForDeadline: ShotPromptWriter.neverExpires
                ) },
                adapterFolder: { _ in throw CancellationError() }
            )
        }
        #expect(await model.scene == nil)
    }
}

@Suite("Shot prompt model settings")
@MainActor
struct ShotPromptModelSettingsTests {
    @Test func defaultsToCaptioningThenSavesIndependentProviderAndModel() async throws {
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let secrets = MemorySecretStore(["anthropic": "caption-key", "openai": "prompt-key"])
        let session = makeTestSession(preferences: defaults.defaults, secrets: secrets)
        session.endpointKind = "anthropic"
        session.modelName = "caption-model"
        #expect(try await session.promptEndpoint().requested == session.endpoint().requested)
        #expect(try await session.promptEndpoint().client is AnthropicClient)
        session.modelName = "new-caption-model"
        #expect(try await session.promptEndpoint().requested == "new-caption-model")
        session.openAIUsesChatGPT = true
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "prompt-model"
        session.rewriteShortShotPrompts = false
        #expect(try await session.promptEndpoint().client is OpenAIResponsesClient)
        #expect(try await session.promptEndpoint().requested == "prompt-model")
        #expect(try session.endpoint().requested == "new-caption-model")
        let reopened = makeTestSession(preferences: defaults.defaults, secrets: secrets)
        #expect(try await reopened.promptEndpoint().requested == "prompt-model")
        #expect(!reopened.rewriteShortShotPrompts)
    }

    @Test func deadlineIsSixtySeconds() async throws {
        let input = ShotPromptWriter.Input(scene: "A silent hallway.", beatFrames: [120], windowSeconds: 5)
        let now = ContinuousClock.now
        let model = ShotPromptModelStub(nil, wait: .seconds(120))
        await #expect(throws: ShotPromptWriter.Failure.self) {
            try await ShotPromptWriter.write(input, using: { .init(client: model) }, waitForDeadline: { deadline in
                #expect(now.duration(to: deadline) >= .seconds(60))
                #expect(ContinuousClock.now.duration(to: deadline) <= .seconds(60))
            })
        }
    }
}

extension ShotPromptWriter {
    /// Tests that expect the model to answer must not race the 60 s wall clock on a loaded CI runner.
    static let neverExpires: @Sendable (ContinuousClock.Instant) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(86400))
    }
}
