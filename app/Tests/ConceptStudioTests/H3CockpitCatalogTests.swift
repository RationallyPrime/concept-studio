import ConceptCore
@testable import ConceptStudio
import Testing

@Suite("H3 Cockpit station catalog")
struct H3CockpitCatalogTests {
    @Test func bundlesUniqueControlsAndChecksTheirDependencies() throws {
        let catalog = try H3CockpitCatalog.load()
        #expect(catalog.stations.first?.title == "Cockpit Deck")
        #expect(catalog.stations.map(\.id) == [
            "prompts", "run", "engine", "patches", "conditioning", "generation", "enhancement", "assembly",
            "plates", "monitoring",
        ])
        let ids = Set(catalog.fields.map(\.id))
        #expect(ids.count == catalog.fields.count)
        for field in catalog.fields {
            #expect(!field.label.isEmpty && !field.section.isEmpty && !field.help.isEmpty)
            for condition in field.conditions ?? [] {
                #expect(ids.contains(condition.field))
                #expect(!condition.values.isEmpty)
            }
            if let minimum = field.minimum, let maximum = field.maximum {
                #expect(minimum <= maximum)
            }
        }
    }

    @Test func actionsAndBranchesMatchTheFixedGraphCompiler() throws {
        let fields = try H3CockpitCatalog.load().fields
        let actions = try #require(fields.first { $0.kind == .stage }?.options)
        #expect(Set(actions) == Set(H3CockpitGraph.Stage.allCases.map(\.rawValue)))
        #expect(Set(fields.filter { $0.kind == .branch }.map(\.id))
            == Set(H3CockpitGraph.Branch.allCases.map(\.rawValue)))
        #expect(fields.first { $0.id == "gptImage" }?.kind == .branch)
        let postQueue = fields.filter { $0.address == nil && $0.kind == .choice }
        #expect(Set(postQueue.map(\.id)) == ["runNumberBehavior", "seedBehavior", "crfBehavior"])
        for field in postQueue {
            #expect(field.options == ["fixed", "increment", "decrement", "randomize"])
        }
    }

    @Test func representsStructuredRowsAndTheActualMediaRoutes() throws {
        let fields = try H3CockpitCatalog.load().fields
        #expect(Set(fields.filter { $0.kind == .shotPrompts }.map(\.id)) == ["35.shots_json", "236.shots_json"])
        #expect(fields.first { $0.kind == .loras }?.id == "155.loras")
        let media = fields.filter { [.image, .video, .audio].contains($0.kind) }
        #expect(Set(media.map(\.id)) == [
            "88.image", "90.image", "92.image", "94.image", "96.image", "98.image", "100.video", "106.audio",
        ])
        let ids = Set(fields.map(\.id))
        #expect(ids.contains("41:117.weight_dtype"))
        #expect(ids.contains("215:205.sage_attention"))
        #expect(ids.contains("216:51.selection.keep_percent"))
        #expect(ids.contains("140.pixel_upscale.temporal_overlap"))
        #expect(ids.contains("201.copies_8"))
        #expect(ids.contains("201.audio_strength_8"))
        #expect(!ids.contains("201.copies_9"))
        #expect(ids.contains("190.preview_frames"))
        #expect(ids.contains("191.preview_frames"))
        #expect(!ids.contains("71.video-preview") && !ids.contains("86.video-preview"))
        #expect(!ids.contains("127.graph_context") && !ids.contains("155.__lm_autocomplete_meta_text"))
        #expect(!ids.contains("111.images.image_1") && !ids.contains("111.mask"))
        #expect(!ids.contains("111.markup") && !ids.contains("102.source_video"))
    }

    @Test func useTheSamePatchAddressRegardlessOfCanvasWidgetPosition() throws {
        let fields = try H3CockpitCatalog.load().fields
        let address = try #require(fields.first { $0.id == "190.preview_fps" }?.address)
        #expect(address.widget == 4)
        let lookup = H3CockpitFieldAddress(node: "190", input: "preview_fps")
        #expect([address: JSONValue.int(12)][lookup] == .int(12))
    }

    @Test func dynamicControlsHonorChoiceAndBranchValues() throws {
        let fields = try H3CockpitCatalog.load().fields
        let condition = try #require(fields.first { $0.id == "49.preset.lora" }?.conditions?.first)
        #expect(condition.matches(.string("Pika Flex 6-step")))
        #expect(condition.matches(.string("Server preset")))
        #expect(!condition.matches(.string("Full 30-step")))
        #expect(!condition.matches(nil))
        let enabled = try #require(fields.first { $0.id == "218.nag_alpha" }?.conditions?.first)
        #expect(enabled.matches(.bool(true)))
        #expect(!enabled.matches(.bool(false)))
    }
}
