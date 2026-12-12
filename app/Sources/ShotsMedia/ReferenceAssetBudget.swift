import Foundation

/// MiniMax H3's reference encoder settings, shared with the pod through its bundled model table.
package struct H3ReferenceBudget: Decodable, Sendable {
    package let refpackHeavyTokenWarning: Int
    package let minimumVaeEdge, refpackShortEdgeCap, spatialMultiple, latentPatchEdge: Int
    package let latentFramesFirst, latentFramesStep: Int
    package let audioSampleRate, audioHopLength, audioTokensPerTick: Int
    package let refmodMaxAudioSeconds, referenceMegapixels: Double
    package let refmodMaxTokens, h3AttentionTokenCeiling, refmodResolution: Int

    package static let shared: Self = {
        struct Row: Decodable {
            let id: String
            let referenceAssets: H3ReferenceBudget?
        }
        struct Table: Decodable {
            let models: [Row]
        }

        do {
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            guard let url = Bundle.module.url(forResource: "model-table", withExtension: "json"),
                  let budget = try decoder.decode(Table.self, from: Data(contentsOf: url)).models
                      .first(where: { $0.id == "minimax-h3" })?.referenceAssets
            else { fatalError("Missing MiniMax H3 reference assets in the bundled model table") }
            return budget
        } catch {
            fatalError("Invalid bundled reference budget: \(error)")
        }
    }()
}

/// A missing format contributes zero. Older artifacts omit their exact count and use the receipt's totals.
package struct BuiltReferenceTokens {
    package let refPack, refMod: Int

    package init(
        packVisual: Int?, packAudio: Int?, mod: Int?, modIncludesAudio: Bool,
        legacyPackVisual: Int, legacyModVisual: Int, legacyAudio: Int
    ) {
        func count(_ artifact: Int?, fallback: Int) -> Int {
            guard let artifact else { return 0 }
            return artifact > 0 ? artifact : fallback
        }
        refPack = count(packVisual, fallback: legacyPackVisual) + count(packAudio, fallback: legacyAudio)
        refMod = count(mod, fallback: legacyModVisual + (modIncludesAudio ? legacyAudio : 0))
    }
}
