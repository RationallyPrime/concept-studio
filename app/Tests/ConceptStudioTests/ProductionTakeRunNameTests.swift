import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

/// Run names and app-written long-take beats at submit.
@MainActor
extension CockpitComfyClientTests {
    @Test(arguments: ["typed", "generated", "failed", "timeout", "unavailable"])
    func renderSubmitsWithBestEffortRunName(outcome: String) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        let scene = try #require(f.project.scenes.first)
        let shot = try #require(scene.shots.first)
        var plan = ShotPlan(writtenShot: "The figure crosses the hall.")
        plan.runName = outcome == "typed" ? "  My own name  " : ""
        plan.controls["35.style"] = .string("Cinematic CG animation")
        plan.controls["35.soundscape"] = .string("Footsteps echo.")
        plan.controls["35.music"] = .string("Low strings.")
        plan.controls["15.notes"] = .string("Internal note")
        let reply = #"{"content":[{"type":"text","text":"{\"name\":\"Hallway Crossing\"}"}],"stop_reason":"end_turn"}"#
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(reply, status: outcome == "failed" ? 503 : 200),
        ], stallPOST: outcome == "timeout")
        defer { Task { await transport.releasePOST() } }
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let secrets = MemorySecretStore(outcome == "unavailable" ? [:] : [
            "anthropic": "key", "openai": "fallback-key", "openrouter": "router-key",
        ])
        let session = makeTestSession(preferences: defaults.defaults, secrets: secrets)
        session.choosePromptModel(.anthropic, "prompt-claude")
        let namer = transport.namer(session: session)
        let take = try await f.project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), runNamer: namer
        ) { _ in throw CancellationError() }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let saved = try f.read(take)
        let expected = outcome == "typed" ? plan.runName : outcome == "generated" ? "Hallway Crossing" : ""
        #expect(saved.runName == expected)
        #expect(saved.execution.promptID == "p")
        let submitted = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: submitted).objectValue?["prompt"]?.objectValue)
        #expect(H3CockpitGraph.Draft(nodes).input("15", "run_name") == .string(take.id.uuidString))
        let requests = await transport.requests
        if outcome == "typed" || outcome == "unavailable" {
            #expect(requests.isEmpty)
        } else {
            // Single attempt on the selected Prompt provider: zero retries and zero shopping to other keys.
            #expect(requests.map(\.httpMethod) == ["POST"])
            #expect(requests.first?.url?.host() == "api.anthropic.com")
            let post = try JSONValue(parsing: #require(requests.first?.httpBody))
            let messages = try #require(post.objectValue?["messages"]?.arrayValue)
            #expect(messages.count == 1)
            #expect(messages.first?.objectValue?["content"]?.arrayValue == [
                .object(["type": .string("text"), "text": .string("""
                Style: Cinematic CG animation
                Shot: The figure crosses the hall.
                Soundscape: Footsteps echo.
                Music: Low strings.
                """)]),
            ])
        }
    }

    @Test(arguments: [24, 40])
    func longTakeSubmitsWriterBeatsAndLeavesThePlanIntact(seconds: Int) async throws {
        let f = try ExecutionFixture()
        defer { f.clean() }
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].frameCount = ShotPlan.frameCount(seconds: Double(seconds))
        let shot = scene.shots[0]
        let direction = "  The figure crosses the hall.\nThe camera follows.  "
        var plan = ShotPlan(writtenShot: direction, requestedSeconds: Double(seconds))
        plan.controls["35.soundscape"] = .string("Footsteps echo.")
        plan.controls["35.music"] = .string("Low strings.")
        plan.controls["15.notes"] = .string("Keep the wide composition.")
        try f.project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let count = seconds == 24 ? 2 : 4
        let beats = (1 ... count).map { "Beat \($0)." }
        let model = StandInLab.writing(beats)
        let defaults = IsolatedDefaults()
        defer { defaults.remove() }
        let session = StudioSession.withLab(preferences: defaults.defaults)
        session.rewriteShortShotPrompts = false
        let writer = session.shotPromptWriter(
            for: plan.recipe(for: shot), about: FactPlace(scene: scene.id, shot: shot.id),
            in: FilmFacts(project: f.project), waitForDeadline: ShotPromptWriter.neverExpires, transport: model
        )
        let take = try await f.project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), writePrompts: writer
        ) { _ in throw CancellationError() }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let post = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: post).objectValue?["prompt"]?.objectValue)
        let draft = H3CockpitGraph.Draft(nodes)
        #expect(draft.input("27", "shot_count") == .int(count))
        #expect(take.request.branches.contains(.manualPrompts))
        #expect(nodes["127"] == nil)
        #expect(draft.input("35", "soundscape") == .string("Footsteps echo."))
        #expect(draft.input("35", "music") == .string("Low strings."))
        #expect(draft.input("15", "notes") == .string("Keep the wide composition."))
        #expect(draft.input("15", "run_name") == .string(take.id.uuidString))
        #expect(nodes["236"] == nil && draft.input("162", "any_02") == .array([.string("35"), .int(0)]))
        let inputs = try #require(nodes["35"]?.objectValue?["inputs"]?.objectValue)
        #expect(!inputs.keys.contains { $0.hasPrefix("text_") })
        let boxes = try JSONValue(parsing: #require(inputs["shots_json"]?.stringValue)).arrayValue
        // The opening is written once and pasted, so every window starts with the same text.
        let windows = beats.map { StandInLab.opening + " " + $0 }
        #expect(boxes?.compactMap { $0.objectValue?["text"]?.stringValue } == windows)
        #expect(try f.read(take).submittedPrompt == windows.joined(separator: "\n\n"))
        let message = try #require(await model.scene)
        let timing = try plan.promptTiming(for: shot)
        #expect(message.hasPrefix("Window count: \(count)\n"))
        let handOver = "Hand-over: the first \(timing.handOverSeconds) seconds of every beat after the first"
        #expect(message.contains(handOver))
        for (index, frames) in timing.beatFrames.enumerated() {
            let expected = "Window \(index + 1): \(timing.windowSeconds) seconds, "
                + "action beat \(Double(frames) / Double(FrameGrid.fps)) seconds."
            #expect(message.contains(expected))
        }
        #expect(try f.project.plan(sceneID: scene.id, shot: shot) == plan)
    }
}
