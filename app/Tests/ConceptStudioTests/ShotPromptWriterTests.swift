import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import ShotsMedia
import Testing

actor ShotPromptModelStub: ModelClient {
    nonisolated let requestedModel = "shot-prompt-model"
    let prompts: [String]?
    let opening: String
    let wait: Duration
    let isLTX: Bool
    let sections: [String: String]?
    private(set) var scene: String?

    init(
        _ prompts: [String]?,
        opening: String = "Live-action, cinematic,",
        wait: Duration = .zero,
        isLTX: Bool = false,
        sections: [String: String]? = nil
    ) {
        self.prompts = prompts
        self.opening = opening
        self.wait = wait
        self.isLTX = isLTX
        self.sections = sections
    }

    func request(
        instructions: String, messages: [ChatMessage], output: OutputRequest, settings: RequestSettings,
        onPartialText: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        if isLTX {
            #expect(instructions == (try? LTXPromptSkill.instructions()))
            #expect(output.name == "LTXShotPrompt")
        } else {
            #expect(instructions.contains("integrated_multimodal_description:"))
            #expect(instructions.contains("Repeat the previous beat's closing sentence word for word"))
            #expect(instructions.contains("Let the references establish appearance"))
            #expect(instructions.contains("emit only the corresponding native labels"))
            #expect(instructions.contains("Name the place by its label"))
            #expect(output.name == "ShotPrompts")
        }
        if case let .text(text) = messages.first?.content.first { scene = text }
        if wait > .zero { try await Task.sleep(for: wait) }
        guard let prompts else { throw URLError(.notConnectedToInternet) }
        var reply: JSONObject = [
            "opening": .string(opening), "prompts": .array(prompts.map(JSONValue.string)),
        ]
        if let sections { reply["sections"] = .object(JSONObject(sections.map { ($0, .string($1)) })) }
        return ModelReply(
            text: JSONValue.object(reply).pythonDumps(),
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
                #expect(error.localizedDescription.contains(ShotPromptWriter.longTakeFailure))
                if prompts == nil {
                    #expect(error.localizedDescription != ShotPromptWriter.longTakeFailure)
                } else {
                    #expect(error.localizedDescription.contains("Return one nonempty prompt per window"))
                }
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
        #expect(try await session.promptEndpoint(for: .writeShotPrompt).requested == session.endpoint().requested)
        #expect(try await session.promptEndpoint(for: .writeShotPrompt).client is AnthropicClient)
        session.modelName = "new-caption-model"
        #expect(try await session.promptEndpoint(for: .writeShotPrompt).requested == "new-caption-model")
        session.openAIUsesChatGPT = true
        session.shotPromptProvider = "openai"
        session.shotPromptModel = "prompt-model"
        session.rewriteShortShotPrompts = false
        #expect(try await session.promptEndpoint(for: .writeShotPrompt).client is OpenAIResponsesClient)
        #expect(try await session.promptEndpoint(for: .writeShotPrompt).requested == "prompt-model")
        #expect(try session.endpoint().requested == "new-caption-model")
        let reopened = makeTestSession(preferences: defaults.defaults, secrets: secrets)
        #expect(try await reopened.promptEndpoint(for: .writeShotPrompt).requested == "prompt-model")
        #expect(!reopened.rewriteShortShotPrompts)
    }

    @Test func deadlineIsSixtySeconds() async throws {
        let input = ShotPromptWriter.Input(scene: "A silent hallway.", beatFrames: [120], windowSeconds: 5)
        let now = ContinuousClock.now
        let model = ShotPromptModelStub(nil, wait: .seconds(120))
        await #expect(throws: ShotPromptWriter.Failure.timedOut) {
            try await ShotPromptWriter.write(input, using: { .init(client: model) }, waitForDeadline: { deadline in
                #expect(now.duration(to: deadline) >= .seconds(60))
                #expect(ContinuousClock.now.duration(to: deadline) <= .seconds(60))
            })
        }
        var scene = try #require(ShotsSamples.twoPersonWalk(small: true).scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let ltxFacts = try ShotPromptCompiler.facts(
            scene: scene, shotID: scene.shots[0].id, catalog: .bundled()
        )
        let ltxModel = ShotPromptModelStub(nil, wait: .seconds(120), isLTX: true)
        await #expect(throws: ShotPromptWriter.Failure.timedOut) {
            try await ShotPromptWriter.writeLTX(
                ltxFacts,
                using: { .init(client: ltxModel) },
                waitForDeadline: { deadline in
                    #expect(now.duration(to: deadline) >= .seconds(60))
                    #expect(ContinuousClock.now.duration(to: deadline) <= .seconds(60))
                }
            )
        }
    }

    @Test func freezeStageCarriesK1CameraSpansLensShiftsAndRigToShotPromptWriter() async throws {
        func k1Mark(_ time: Double, z: Double, focalLength: Double = 35) -> CameraMark {
            CameraMark(
                id: "m_\(time)", time: time, hold: 0, easeIn: 0, easeOut: 0,
                position: Vec3(0, 1.6, z), pan: 0, tilt: 0, roll: 0, focalLength: focalLength
            )
        }
        func freezeAndCapture(marks: [CameraMark], rig: Rig = .sticks, intensity: Double = 0) async throws
            -> PromptFacts {
            let root = temporaryTestDirectory("k1-stage-b2")
            defer { try? FileManager.default.removeItem(at: root) }
            var project = try ProductionProject.create(at: root)
            var scene = try project.createScene(named: "K1")
            scene.shots[0].frameCount = 73
            scene.shots[0].camera.rig = rig
            scene.shots[0].camera.rigIntensity = intensity
            scene.shots[0].camera.marks = marks
            try ShotsDocumentFile.save(
                ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
                to: project.shotsURL(for: scene.id)
            )
            let plan = ShotPlan(writtenShot: "The camera moves through the hall.")
            var captured: ShotPromptWriter.Input?
            _ = try await project.freezeTake(
                scene: scene, shot: scene.shots[0], plan: plan, catalog: .bundled(),
                writePrompts: { input in
                    captured = input
                    return ["integrated_multimodal_description: The camera moves through the hall."]
                },
                adapterFolder: { _ in throw CancellationError() }
            )
            let input = try #require(captured)
            let marker = try #require(input.message.range(of: "Shot facts (JSON):\n")?.upperBound)
            let end = try #require(input.message.range(of: "\n\nScene:\n")?.lowerBound)
            return try JSONDecoder().decode(PromptFacts.self, from: Data(input.message[marker ..< end].utf8))
        }

        // K1 Example 2: early push (12..36) vs late push (36..60) preserved in Stage b2 JSON.
        let early = try await freezeAndCapture(marks: [
            k1Mark(0, z: 6), k1Mark(0.5, z: 6), k1Mark(1.5, z: 5), k1Mark(3, z: 5),
        ])
        let late = try await freezeAndCapture(marks: [
            k1Mark(0, z: 6), k1Mark(1.5, z: 6), k1Mark(2.5, z: 5), k1Mark(3, z: 5),
        ])
        #expect(early.cameraLegs.map { [$0.fromFrame, $0.toFrame] } == [[0, 12], [12, 36], [36, 72]])
        #expect(late.cameraLegs.map { [$0.fromFrame, $0.toFrame] } == [[0, 36], [36, 60], [60, 72]])

        // K1 Example 6: 5% vs 15% lens change preserved in Stage b2 JSON.
        let subtleLens = try await freezeAndCapture(marks: [
            k1Mark(0, z: 6, focalLength: 35), k1Mark(3, z: 6, focalLength: 36.75),
        ])
        let zoomLens = try await freezeAndCapture(marks: [
            k1Mark(0, z: 6, focalLength: 35), k1Mark(3, z: 6, focalLength: 40.25),
        ])
        #expect(subtleLens.cameraLegs.first?.focalLength == [35, 36.75])
        #expect(zoomLens.cameraLegs.first?.focalLength == [35, 40.25])

        // K1 Example 9: rig type and shake preserved in Stage b2 JSON.
        let handheld = try await freezeAndCapture(
            marks: [k1Mark(0, z: 6), k1Mark(3, z: 4)], rig: .handheld, intensity: 1
        )
        let crane = try await freezeAndCapture(
            marks: [k1Mark(0, z: 6), k1Mark(3, z: 4)], rig: .crane, intensity: 0.5
        )
        #expect(handheld.cameraRig == .handheld && handheld.shake == .strong)
        #expect(crane.cameraRig == .crane && crane.shake == nil)
    }
}

extension ShotPromptWriter {
    /// Tests that expect the model to answer must not race the 60 s wall clock on a loaded CI runner.
    static let neverExpires: @Sendable (ContinuousClock.Instant) async throws -> Void = { _ in
        try await Task.sleep(for: .seconds(86400))
    }
}
