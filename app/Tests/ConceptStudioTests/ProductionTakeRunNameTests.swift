import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Testing

/// Run names and long-take writer beats at submit.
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
        let catalog = #"{"data":[{"id":"claude-haiku-5-5"}]}"#
        let reply = #"{"content":[{"type":"text","text":"{\"name\":\"Hallway Crossing\"}"}],"stop_reason":"end_turn"}"#
        let transport = RunNameTestTransport([
            RunNameTestTransport.reply(catalog),
            RunNameTestTransport.reply(reply, status: outcome == "failed" ? 503 : 200),
        ], stallPOST: outcome == "timeout")
        defer { Task { await transport.releasePOST() } }
        let keys = StaticKeyStore(outcome == "unavailable" ? [:] : [.anthropic: "key", .openai: "fallback-key"])
        let namer = try transport.namer(keys: keys)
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
            // A failed call hands over to the next access: here the OpenAI key's model list is checked next.
            #expect(requests.map(\.httpMethod) == (outcome == "failed" ? ["GET", "POST", "GET"] : ["GET", "POST"]))
            let post = try JSONValue(parsing: #require(requests.first { $0.httpMethod == "POST" }?.httpBody))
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
        let take = try await f.project.freezeTake(scene: scene, shot: shot, plan: plan, catalog: .bundled()) { _ in
            throw CancellationError()
        }
        try f.admit(take)
        let wire = CockpitComfyTestProtocol.session(replies: [
            .init(#"{"prompt_id":"p"}"#), f.history([], failure: true),
        ])
        defer { wire.invalidateAndCancel() }
        try await f.renderer(wire).submit(take, rental: nil, approve: {})
        let post = try #require(CockpitComfyTestProtocol.script.withLock { $0.requests.first?.httpBody })
        let nodes = try #require(JSONValue(parsing: post).objectValue?["prompt"]?.objectValue)
        let draft = H3CockpitGraph.Draft(nodes)
        let count = seconds == 24 ? 2 : 4
        #expect(draft.input("27", "shot_count") == .int(count))
        #expect(draft.input("127", "scene") == .string(direction))
        #expect(draft.input("127", "backend") == .string("OpenRouter"))
        #expect(draft.input("127", "openrouter_model") == .string("anthropic/claude-sonnet-5.5"))
        #expect(draft.input("127", "options") == .array([.string("140"), .int(0)]))
        #expect(draft.input("35", "soundscape") == .string("Footsteps echo."))
        #expect(draft.input("35", "music") == .string("Low strings."))
        #expect(draft.input("15", "notes") == .string("Keep the wide composition."))
        #expect(draft.input("15", "run_name") == .string(take.id.uuidString))
        #expect(nodes["236"] == nil && draft.input("162", "any_02") == .array([.string("35"), .int(0)]))
        #expect(try draft.reachable(from: ["71"])["127"] != nil)
        let inputs = try #require(nodes["35"]?.objectValue?["inputs"]?.objectValue)
        #expect(inputs.keys.filter { $0.hasPrefix("text_") }.count == count)
        for index in 0 ..< count {
            #expect(draft.input("35", "text_\(index + 1)") == .array([.string("127"), .int(index)]))
        }
        #expect(try f.project.plan(sceneID: scene.id, shot: shot) == plan)
    }
}
