import ConceptCore
import Foundation

/// The managed H3 kit's image checkpoint and VAE. ComfyUI names are relative to each loader's own root.
enum H3ImageGraph {
    enum Source {
        case references(String)
        case edit(String)
        case text
    }

    struct Adapter: Equatable {
        /// `conceptstudio/<digest>.safetensors` under the worker's LoRA folder.
        let name: String
        let strength: Double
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
        prompt: String, width: Int, height: Int, seeds: [Int], source: Source, prefix: String,
        adapters: [Adapter] = []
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

        // Each adapter changes the model the one before it returned. Every sampler reads the last.
        var model = link("model")
        for (index, adapter) in adapters.enumerated() {
            guard (0 ... 100).contains(adapter.strength) else {
                throw StudioError.message("Choose an adapter strength from 0 to 100.")
            }
            graph["adapter\(index)"] = node("LoraLoaderModelOnly", [
                "model": model, "lora_name": .string(adapter.name), "strength_model": .double(adapter.strength),
            ])
            model = link("adapter\(index)")
        }

        // Share the encoded scene. Sample independently and save the pictures in the receipt's seed order.
        var batch = JSONObject()
        for (index, seed) in seeds.enumerated() {
            let sampler = "sample\(index)"
            let image = "decode\(index)"
            graph[sampler] = node("KSampler", [
                "model": model, "seed": .int(seed), "steps": .int(steps), "cfg": .double(1),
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

    /// Reject arbitrary graphs or mismatched assets before any RunPod Serverless still submission.
    static func validateSubmission(_ payload: JSONObject) throws {
        guard let graph = payload["graph"]?.objectValue,
              let positive = graph["positive"]?.objectValue,
              let posClass = positive["class_type"]?.stringValue,
              let posInputs = positive["inputs"]?.objectValue,
              let prompt = posInputs["prompt"]?.stringValue,
              let width = posInputs["width"]?.intValue,
              let height = posInputs["height"]?.intValue,
              let prefix = graph[outputNode]?.objectValue?["inputs"]?.objectValue?["filename_prefix"]?.stringValue,
              prefix.wholeMatch(
                  of: /still-[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}/
              ) != nil else {
            throw RunPodServerless.SubmissionRejected(detail: "Review the H3 Image graph before rendering.")
        }
        let count = graph["batch"] != nil ? 4 : 1
        let seeds = (0 ..< count)
            .compactMap { graph["sample\($0)"]?.objectValue?["inputs"]?.objectValue?["seed"]?.intValue }
        guard seeds.count == count else {
            throw RunPodServerless.SubmissionRejected(detail: "Review the H3 Image seeds before rendering.")
        }
        let source: Source
        let expectedAssetKey: String?
        if posClass == "H3ForgeRefPackImageConditioning" {
            guard let name = posInputs["references"]?.stringValue,
                  name.wholeMatch(of: /conceptstudio\/[0-9a-f]{64}\.references\.safetensors/) != nil else {
                throw RunPodServerless.SubmissionRejected(detail: "Choose a staged visual RefPack scene.")
            }
            source = .references(name)
            expectedAssetKey = name
        } else if posClass == "MiniMaxH3ImageConditioning", graph["original"] != nil {
            guard let name = graph["original"]?.objectValue?["inputs"]?.objectValue?["image"]?.stringValue,
                  name.wholeMatch(of: /[0-9a-f]{64}\.png/) != nil else {
                throw RunPodServerless.SubmissionRejected(detail: "Choose a digest-named PNG original picture.")
            }
            source = .edit(name)
            expectedAssetKey = name
        } else if posClass == "MiniMaxH3ImageConditioning" {
            source = .text
            expectedAssetKey = nil
        } else {
            throw RunPodServerless.SubmissionRejected(detail: "Unsupported H3 Image conditioning node.")
        }
        let adapters = try submittedAdapters(graph)
        let expected: JSONObject
        do {
            expected = try make(
                prompt: prompt, width: width, height: height, seeds: seeds, source: source, prefix: prefix,
                adapters: adapters
            )
        } catch {
            throw RunPodServerless.SubmissionRejected(detail: error.localizedDescription)
        }
        guard graph == expected else {
            throw RunPodServerless.SubmissionRejected(detail: "Send only the app’s approved H3 Image graph.")
        }
        let assets = payload["assets"]?.objectValue ?? [:]
        let names = Set(adapters.map(\.name))
        for name in names {
            let digest = (name as NSString).lastPathComponent.prefix(64)
            guard let file = assets[name]?.objectValue, Set(file.pairs.map(\.key)) == ["url", "sha256", "bytes"],
                  file["sha256"]?.stringValue == String(digest), file["bytes"]?.intValue ?? 0 > 0 else {
                throw RunPodServerless.SubmissionRejected(detail: "Supply each H3 Image adapter as one pinned file.")
            }
        }
        if let expectedAssetKey {
            guard assets.pairs.count == names.count + 1, let entry = assets[expectedAssetKey]?.objectValue,
                  let digest = entry["sha256"]?.stringValue, digest.wholeMatch(of: /[0-9a-f]{64}/) != nil,
                  URL(fileURLWithPath: expectedAssetKey).lastPathComponent.split(separator: ".")
                      .first == Substring(digest)
            else {
                throw RunPodServerless.SubmissionRejected(detail: "Supply the single verified H3 Image input asset.")
            }
        } else if assets.pairs.count != names.count {
            throw RunPodServerless.SubmissionRejected(detail: "Text-only H3 Image stills accept no other assets.")
        }
    }

    private static func submittedAdapters(_ graph: JSONObject) throws -> [Adapter] {
        var adapters: [Adapter] = []
        while let node = graph["adapter\(adapters.count)"] {
            guard let inputs = node.objectValue?["inputs"]?.objectValue,
                  let name = inputs["lora_name"]?.stringValue,
                  name.wholeMatch(of: /conceptstudio\/[0-9a-f]{64}\.safetensors/) != nil,
                  let strength = inputs["strength_model"]?.doubleValue else {
                throw RunPodServerless.SubmissionRejected(detail: "Choose a staged H3 Image adapter.")
            }
            adapters.append(Adapter(name: name, strength: strength))
        }
        return adapters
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
