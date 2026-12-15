import Foundation

/// MiniMax H3's reference encoder settings, shared with the pod through its bundled model table.
package struct H3ReferenceBudget: Decodable, Sendable {
    package let referenceMegapixels: Double
    package let maxNameCharacters, maxTriggerCharacters, maxDescriptionCharacters: Int
    package let minimumVaeEdge, refpackShortEdgeCap, spatialMultiple, latentPatchEdge: Int
    package let latentFramesFirst, latentFramesStep: Int
    package let audioSampleRate, audioHopLength, audioTokensPerTick: Int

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
