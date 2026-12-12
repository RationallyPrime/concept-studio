@testable import ConceptStudio
import Foundation
import Testing

struct RefPackDescriptionTests {
    private func asset(_ description: String, byCaptioner: Bool?) -> ProductionAsset {
        var asset = ProductionAsset(assetID: UUID(), slug: "violet", name: "Violet", role: .character)
        asset.description = description
        asset.descriptionByCaptioner = byCaptioner
        return asset
    }

    /// Text the captioner already wrote on the asset page is built as it is, not sent to the captioner again.
    @Test func captionerTextIsBuiltAsItIs() {
        let config = ProjectReferenceEditor.initialConfig(
            productionAsset: asset("A rider in flight leathers.", byCaptioner: true), restoration: nil
        )
        #expect(config.referenceDescription == "A rider in flight leathers.")
        #expect(config.descriptionAuthoredByCaptioner)
    }

    @Test(arguments: [false, nil] as [Bool?])
    func theUsersOwnNotesGoToTheCaptioner(byCaptioner: Bool?) {
        let config = ProjectReferenceEditor.initialConfig(
            productionAsset: asset("short hair, scar on the left cheek", byCaptioner: byCaptioner), restoration: nil
        )
        #expect(!config.descriptionAuthoredByCaptioner)
    }

    @Test func anEmptyDescriptionIsWrittenOnBuild() {
        let config = ProjectReferenceEditor.initialConfig(
            productionAsset: asset("  ", byCaptioner: true), restoration: nil
        )
        #expect(!config.descriptionAuthoredByCaptioner)
    }

    @Test func anAssetSavedBeforeTheFlagExistedStillOpens() throws {
        let json = #"{"assetID":"\#(UUID().uuidString)","slug":"violet","name":"Violet","#
            + #""role":"character","description":"Notes","pictures":[]}"#
        let decoded = try JSONDecoder().decode(ProductionAsset.self, from: Data(json.utf8))
        #expect(decoded.descriptionByCaptioner == nil && decoded.description == "Notes")
    }
}
