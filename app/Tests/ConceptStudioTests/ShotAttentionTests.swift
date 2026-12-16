import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import SwiftUI
import Testing

@MainActor
struct ShotAttentionTests {
    @Test func savedSageTwoCannotStartManagedWorkWhileExternalServersKeepTheirOwnOptions() async throws {
        let root = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Room")
        let shot = scene.shots[0]
        var plan = ShotPlan(writtenShot: "The door opens.")
        plan.branches.insert(.sageAttention)
        plan.controls["215:205.sage_attention"] = .string("auto")
        try project.savePlan(plan, sceneID: scene.id, shotID: shot.id)
        let saved = try project.plan(sceneID: scene.id, shot: shot)
        await #expect(throws: StudioError.self) {
            try await project.freezeTake(
                scene: scene, shot: shot, plan: saved, catalog: .bundled(),
                adapterFolder: { _ in throw CancellationError() }
            )
        }
        let graph = try ShotPlan.graph()
        let field = try #require(ShotPlan.catalog?.fields.first { $0.address == H3CockpitGraph.sageMode })
        let options = try #require(field.options)
        #expect(options.contains("auto"))
        for option in options {
            let nodes = try graph.prompt(
                for: graph.defaults, stage: .generateOnly, branches: [.sageAttention],
                overrides: [H3CockpitGraph.sageMode: .string(option)]
            )
            if ["disabled", "sageattn3", "sageattn3_per_block_mean"].contains(option) {
                try H3CockpitGraph.checkStockSampling(in: nodes)
            } else {
                #expect(throws: StudioError.self) { try H3CockpitGraph.checkStockSampling(in: nodes) }
            }
        }
        plan.branches.remove(.sageAttention)
        _ = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled(), adapterFolder: { _ in throw CancellationError() }
        )
    }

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
