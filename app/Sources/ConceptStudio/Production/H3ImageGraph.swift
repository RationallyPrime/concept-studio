import ConceptCore
import Foundation

/// The managed H3 kit's image checkpoint and VAE. ComfyUI names are relative to each loader's own root.
enum H3ImageGraph {
    enum Source {
        case references(String)
        case edit(String)
        case text
    }

    static let checkpoint = "minimax_h3_image_pruned_int8_convrot.safetensors"
    static let encoder = "qwen3vl_32b_heretic_minimax_h3_nvfp4.safetensors"
    static let decoder = "vae/minimax_h3_image_vae_fp16.safetensors"
    static let steps = 6
    static let outputNode = "save"

    static func validateSize(width: Int, height: Int) throws {
        guard [width, height].allSatisfy({ (64 ... 16384).contains($0) && $0.isMultiple(of: 32) }) else {
            throw StudioError.message("Use H3 Image dimensions from 64 to 16384 pixels in steps of 32.")
        }
    }

    static func make(
        prompt: String, width: Int, height: Int, seeds: [Int], source: Source, prefix: String
    ) throws -> JSONObject {
        guard !prompt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("Describe the picture or the change you want.")
        }
        try validateSize(width: width, height: height)
        guard [1, 4].contains(seeds.count), Set(seeds).count == seeds.count, seeds.allSatisfy({ $0 >= 0 }) else {
            throw StudioError.message("Choose one seed or four different seeds for H3 Image.")
        }
        func node(_ type: String, _ inputs: JSONObject) -> JSONValue {
            .object(["class_type": .string(type), "inputs": .object(inputs)])
        }
        func link(_ id: String, _ slot: Int = 0) -> JSONValue {
            .array([.string(id), .int(slot)])
        }
        var graph: JSONObject = [
            "model": node("UNETLoader", ["unet_name": .string(checkpoint), "weight_dtype": .string("default")]),
            "clip": node("CLIPLoader", [
                "clip_name": .string(encoder), "type": .string("minimax"), "device": .string("default"),
            ]),
            "vae": node("VAELoader", ["vae_name": .string(decoder)]),
            "zero": node("ConditioningZeroOut", ["conditioning": link("positive")]),
        ]
        var inputs: JSONObject = [
            "clip": link("clip"), "prompt": .string(prompt), "width": .int(width), "height": .int(height),
        ]
        switch source {
        case let .references(name):
            guard name.hasSuffix(ReferenceAssetPaths.referencesSuffix), !name.hasPrefix("refpack: ") else {
                throw StudioError.message("Choose a saved still-only RefPack scene for H3 Image.")
            }
            inputs["references"] = .string(name)
            graph["positive"] = node("H3ForgeRefPackImageConditioning", inputs)
        case let .edit(name):
            graph["original"] = node("LoadImage", ["image": .string(name)])
            inputs["vae"] = link("vae")
            inputs["images.image_1"] = link("original")
            graph["positive"] = node("MiniMaxH3ImageConditioning", inputs)
        case .text:
            graph["positive"] = node("MiniMaxH3ImageConditioning", inputs)
        }

        // Share the encoded scene. Sample independently and save the pictures in the receipt's seed order.
        var batch = JSONObject()
        for (index, seed) in seeds.enumerated() {
            let sampler = "sample\(index)"
            let image = "decode\(index)"
            graph[sampler] = node("KSampler", [
                "model": link("model"), "seed": .int(seed), "steps": .int(steps), "cfg": .double(1),
                "sampler_name": .string("euler"), "scheduler": .string("simple"), "denoise": .double(1),
                "positive": link("positive"), "negative": link("zero"), "latent_image": link("positive", 1),
            ])
            graph[image] = node("VAEDecode", ["samples": link(sampler), "vae": link("vae")])
            batch["images.image\(index)"] = link(image)
        }
        if seeds.count > 1 { graph["batch"] = node("BatchImagesNode", batch) }
        graph[outputNode] = node("SaveImage", [
            "images": link(seeds.count == 1 ? "decode0" : "batch"), "filename_prefix": .string(prefix),
        ])
        return graph
    }

    /// Staged files are intentionally absent until after this check.
    static func check(_ graph: JSONObject, on client: CockpitComfyClient) async throws {
        let classes = Set(graph.pairs.compactMap { $0.value.objectValue?["class_type"]?.stringValue })
        let catalog = try await client.installedChoices(classes: classes)
        try validate(classes: classes, catalog: catalog)
    }

    private static func validate(classes: Set<String>, catalog: CockpitPodCatalog) throws {
        if let missing = classes.subtracting(catalog.options.keys).sorted().first {
            throw StudioError.message("The render pod needs the H3 Image node \(missing).")
        }
        for (kind, field, file) in [
            ("UNETLoader", "unet_name", checkpoint), ("CLIPLoader", "clip_name", encoder),
            ("VAELoader", "vae_name", decoder),
        ] where catalog.options[kind]?[field]?.contains(file) != true {
            throw StudioError
                .message("The render pod needs \(file) for H3 Image. Check its model downloads in Compute.")
        }
    }
}
