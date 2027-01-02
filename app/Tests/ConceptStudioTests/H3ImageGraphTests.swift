import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

@Suite("Native H3 still generation and editing")
struct H3ImageGraphTests {
    private let scene = "conceptstudio/scene.references.safetensors"
    private let prompt = "<Character 1> wears <Outfit 1> beside the window at <Location 1>."

    @Test func fourPicturesShareOneSceneAndRetainSeedOrder() throws {
        let seeds = [81, 2, 5, 33]
        let graph = try H3ImageGraph.make(
            prompt: prompt, width: 768, height: 448, seeds: seeds, source: .references(scene), prefix: "fitting"
        )
        func inputs(_ node: String) throws -> JSONObject {
            try #require(graph[node]?.objectValue?["inputs"]?.objectValue)
        }
        func link(_ node: String, _ slot: Int = 0) -> JSONValue {
            .array([.string(node), .int(slot)])
        }
        let kinds = graph.pairs.compactMap { $0.value.objectValue?["class_type"]?.stringValue }
        #expect(kinds.count(where: { $0 == "H3ForgeRefPackImageConditioning" }) == 1)
        #expect(!kinds.contains("LoadImage") && !kinds.contains("VAEEncode"))
        #expect(!kinds.contains(where: { $0.contains("Lora") || $0.contains("Video") }))
        let positive = try inputs("positive")
        #expect(positive["references"] == .string(scene))
        #expect(positive["prompt"] == .string(prompt))
        #expect(positive["width"] == .int(768) && positive["height"] == .int(448))
        #expect(positive["vae"] == nil)
        #expect(try inputs("model")["unet_name"] == .string("minimax_h3_image_pruned_int8_convrot.safetensors"))
        #expect(try inputs("clip")["type"] == .string("minimax"))
        #expect(try inputs("vae")["vae_name"] == .string("vae/minimax_h3_image_vae_fp16.safetensors"))
        let batch = try inputs("batch")
        for (index, seed) in seeds.enumerated() {
            let sample = try inputs("sample\(index)")
            #expect(sample["seed"] == .int(seed))
            #expect(sample["steps"] == .int(6))
            #expect(sample["positive"] == link("positive"))
            #expect(sample["latent_image"] == link("positive", 1))
            #expect(try inputs("decode\(index)")["samples"] == link("sample\(index)"))
            #expect(batch["images.image\(index)"] == link("decode\(index)"))
        }
        #expect(graph[H3ImageGraph.outputNode]?.objectValue?["class_type"] == .string("SaveImage"))
        #expect(try inputs(H3ImageGraph.outputNode)["images"] == link("batch"))
    }

    @Test func editingAnchorsTheUploadedPictureAndTextHasNoHiddenSource() throws {
        func graph(_ source: H3ImageGraph.Source) throws -> JSONObject {
            try H3ImageGraph.make(
                prompt: "Light the window.", width: 768, height: 448, seeds: [6], source: source, prefix: "light"
            )
        }
        let edit = try graph(.edit("approved.png"))
        let node = try #require(edit["positive"]?.objectValue)
        let inputs = try #require(node["inputs"]?.objectValue)
        #expect(node["class_type"] == .string("MiniMaxH3ImageConditioning"))
        #expect(inputs["images.image_1"] == .array([.string("original"), .int(0)]))
        #expect(inputs["vae"] == .array([.string("vae"), .int(0)]))
        #expect(edit["original"]?.objectValue?["inputs"]?.objectValue?["image"] == .string("approved.png"))
        #expect(edit["batch"] == nil && inputs["references"] == nil)
        let text = try graph(.text)
        #expect(text["original"] == nil)
        #expect(text["positive"]?.objectValue?["inputs"]?.objectValue?["images.image_1"] == nil)
    }

    @Test func invalidCanvasSeedsAndVideoMenuLabelsFailLocally() {
        func request(width: Int = 768, seeds: [Int] = [8], name: String) throws {
            _ = try H3ImageGraph.make(
                prompt: prompt, width: width, height: 448, seeds: seeds, source: .references(name), prefix: "still"
            )
        }
        #expect(throws: StudioError.self) { try request(width: 767, name: scene) }
        #expect(throws: StudioError.self) { try request(seeds: [1, 1, 2, 3], name: scene) }
        #expect(throws: StudioError.self) { try request(seeds: [], name: scene) }
        #expect(throws: StudioError.self) { try request(name: "refpack: " + scene) }
    }
}
