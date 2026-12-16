import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

@MainActor
struct ShotAttentionTests {
    @Test func attentionSelectionSurvivesReopenAndReachesTheGenerationGraph() async throws {
        let scene = PrevisScene.make(id: "scene", name: "Door", takeID: "take", shotID: "shot", cameraMarkID: "mark")
        var shot = try #require(scene.shots.first)
        shot.prompt = ShotPrompt(text: "The door opens.", sceneRevision: 0, writtenBy: "user")
        let graph = try ShotPlan.graph()
        var plan = ShotPlan()
        func reopened() throws -> TakeRequest {
            let saved = try JSONDecoder().decode(ShotPlan.self, from: JSONEncoder().encode(plan))
            return try saved.request(for: shot, id: UUID(), seed: 42, inputs: [], graph: graph)
        }
        func press(_ label: String) async throws {
            let controls = ShotControls(content: VStack {
                ShotAdvancedControls(section: .attention, plan: Binding(get: { plan }, set: { plan = $0 }))
            })
            defer { controls.close() }
            try await controls.press(label)
        }
        func choices() -> Set<String> {
            Set(ShotAdvancedControls.fields(in: .attention, plan: plan, graph: graph).map(\.id))
        }
        #expect(choices().isSuperset(of: ["300.sol_start_percent", "300.sol_tau", "41.weight_dtype"]))
        #expect(!choices().contains("52.mode"))
        let original = try reopened()
        #expect(original.controls["300.sol_start_percent"]?.doubleValue == 0.2)
        #expect(original.controls["300.sparse_attention"] == .string("sol-attn"))

        try await press("H3Forge Flex Attention")
        #expect(choices().contains("52.mode") && !choices().contains("300.sol_tau"))
        plan.controls["41.weight_dtype"] = .string("fp8_e4m3fn")
        let flex = try reopened()
        #expect(flex.graph["52"] != nil && flex.controls["300.sparse_attention"] == .string("off"))
        #expect(flex.controls["41.weight_dtype"] == .string("fp8_e4m3fn"))

        try await press("H3Forge Flex Attention")
        let dense = try reopened()
        #expect(dense.graph["52"] == nil && dense.controls["300.sparse_attention"] == .string("off"))
        try await press("H3Forge Flex Attention")
        try await press("Sol Sparse Attention")
        try await press("Patch Sage Attention")
        try await press("INT8 Backend")
        let patched = try reopened()
        #expect(patched.graph["52"] == nil && patched.controls["300.sparse_attention"] == .string("sol-attn"))
        #expect(patched.graph["206"] != nil && patched.graph["215:205"] != nil)
    }
}
