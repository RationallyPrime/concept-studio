import ConceptCore
@testable import ConceptStudio
import Testing

@Suite("H3 Cockpit station catalog")
struct H3CockpitCatalogTests {
    @Test func useTheSamePatchAddressRegardlessOfCanvasWidgetPosition() throws {
        let fields = try H3CockpitCatalog.load().fields
        let address = try #require(fields.first { $0.id == "190.preview_fps" }?.address)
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
        let enabled = try #require(fields.first { $0.id == "300.nag_alpha" }?.conditions?.first)
        #expect(enabled.matches(.bool(true)))
        #expect(!enabled.matches(.bool(false)))
    }
}
