import ConceptCore
import Foundation
import ShotsMedia

enum H3VideoVariant: String, Codable, CaseIterable, Identifiable {
    case fl2va, ref2va

    var id: Self {
        self
    }

    var title: String {
        self == .fl2va ? "FL2VA" : "Ref2VA"
    }

    init(hasRefPack: Bool) {
        self = hasRefPack ? .ref2va : .fl2va
    }
}

struct HubImportedAdapter: Codable, Equatable, Identifiable, Sendable {
    let id: UUID
    let source: HubArtifactOrigin
    let variant: H3VideoVariant
    let trigger: String

    var name: String {
        (source.path as NSString).lastPathComponent
    }

    var relativePath: String {
        ".conceptstudio/adapters/\(id.uuidString)/\(name)"
    }

    static func inspect(_ file: URL, metadata: [JSONValue]) throws -> H3VideoVariant? {
        let header = try SafetensorsHeader.read(at: file)
        var evidence = metadata.flatMap(modelValues)
        evidence += modelValues(.object(JSONObject(header.metadata.map { ($0.key, .string($0.value)) })))
        let normalized = evidence.map { value in
            value.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        }
        if normalized.contains(where: {
            $0.replacingOccurrences(of: "_", with: "").contains("h3image")
                || ["image", "image_only", "text_to_image", "image_to_image"].contains($0)
        }) {
            throw StudioError.message("This adapter targets H3 Image. Choose an H3 video adapter.")
        }
        if normalized.contains(where: { value in
            ["stable_diffusion", "sdxl", "flux", "wan2", "wan_2", "ltx", "qwen_image", "z_image"]
                .contains(where: value.contains)
        }) {
            throw StudioError
                .message("The adapter's model metadata identifies a different model family. Choose H3 video.")
        }
        try validateWeights(header)
        var variants = Set<H3VideoVariant>()
        for value in normalized + header.tensorNames.map({ $0.lowercased() }) {
            if value.contains("fl2va") { variants.insert(.fl2va) }
            if value.contains("ref2va") || value.contains("transformer_ref") { variants.insert(.ref2va) }
        }
        return variants.count == 1 ? variants.first : nil
    }

    private static func modelValues(_ value: JSONValue) -> [String] {
        if let elements = value.arrayValue { return elements.flatMap(modelValues) }
        guard let object = value.objectValue else { return [] }
        let fields: Set = [
            "base_model", "base_model_name_or_path", "model_family", "model_type", "model_variant", "partition",
            "variant", "arch", "ss_base_model_version", "ss_sd_model_name", "modelspec.architecture", "name_or_path",
            "pipeline_tag",
            "model_name", "checkpoint", "model", "target_model",
        ]
        return object.pairs.flatMap { key, child in
            if fields.contains(key.lowercased()) {
                if let value = child.stringValue { return [value] }
                return child.arrayValue?.compactMap(\.stringValue) ?? modelValues(child)
            }
            return modelValues(child)
        }
    }

    private static func validateWeights(_ header: SafetensorsHeader.Parsed) throws {
        let weights = header.tensorShapes
        var checked = Set<String>()
        var targets = Set<String>()
        for key in weights.keys.sorted() where !checked.contains(key) {
            guard let pair = pairSuffixes.first(where: { key.hasSuffix($0.input) }) else { continue }
            let root = String(key.dropLast(pair.input.count))
            let target = try prunedTarget(root)
            let outputKey = root + pair.output
            guard let input = weights[key], let output = weights[outputKey], input.count == 2, output.count == 2,
                  input[0] > 0, output[1] == input[0] else {
                throw StudioError.message("The adapter has a missing or incompatible LoRA weight pair for \(root).")
            }
            try validateShape([output[0], input[1]], expected: target.shape, root: root)
            guard targets.insert(target.name).inserted else {
                throw StudioError.message("The adapter contains multiple LoRA updates for \(target.name).")
            }
            checked.formUnion([key, outputKey])
            if let alpha = weights[root + ".alpha"], alpha.isEmpty || alpha == [1] {
                checked.insert(root + ".alpha")
            }
        }
        for key in weights.keys.sorted() where !checked.contains(key) {
            guard key.hasSuffix(".diff"), let shape = weights[key] else {
                throw StudioError.message("This adapter contains an unsupported LoRA tensor (\(key)).")
            }
            let root = String(key.dropLast(".diff".count))
            try validateShape(shape, expected: prunedTarget(root).shape, root: root)
        }
        guard !targets.isEmpty else { throw StudioError.message("This file has no supported H3 LoRA weight pairs.") }
    }

    /// These suffixes are accepted by the render pod's ComfyUI LoRA loader.
    private static let pairSuffixes = [
        (input: ".lora_A.weight", output: ".lora_B.weight"),
        (input: ".lora_down.weight", output: ".lora_up.weight"),
        (input: "_lora.down.weight", output: "_lora.up.weight"),
        (input: ".lora.down.weight", output: ".lora.up.weight"),
        (input: ".lora_A", output: ".lora_B"),
        (input: ".lora_linear_layer.down.weight", output: ".lora_linear_layer.up.weight"),
        (input: ".lora_A.default.weight", output: ".lora_B.default.weight"),
    ]

    private static func validateShape(_ shape: [Int], expected: [Int], root: String) throws {
        if expected.last == 8, shape.count == 2, shape[1] != 8 {
            throw StudioError.message(
                "This adapter uses \(shape[1])-wide AdaLN weights. ConceptStudio's pruned H3 checkpoints require 8."
            )
        }
        guard shape == expected else {
            throw StudioError.message("The pruned H3 checkpoint expects \(expected) for \(root), but found \(shape).")
        }
    }

    private static func prunedTarget(_ root: String) throws -> (name: String, shape: [Int]) {
        guard let name = renderWeightNames[root], let shape = prunedWeightShapes[name] else {
            throw StudioError.message("The pruned H3 video checkpoints have no supported LoRA target named \(root).")
        }
        return (name, shape)
    }

    private static let renderWeightNames: [String: String] = Dictionary(
        uniqueKeysWithValues: prunedWeightShapes.keys
            .flatMap { name in
                [
                    (name, name),
                    ("diffusion_model." + name, name),
                    ("lora_unet_" + name.replacingOccurrences(of: ".", with: "_"), name),
                ]
            }
    )

    /// Native pruned FL2VA and Singularity Ref2VA share these linear weight shapes.
    private static let prunedWeightShapes: [String: [Int]] = {
        let attentionAndMLP = [
            "attn.qkv_proj": [21504, 5376], "attn.out_proj": [5376, 7168],
            "mlp.fc1": [28672, 5376], "mlp.fc2": [5376, 14336],
        ]
        var shapes = [
            "audio_patch_proj": [5376, 32], "condition_proj": [5376, 5120], "video_patch_proj": [5376, 96],
            "final_layer.audio_out": [32, 5376], "final_layer.video_out": [96, 5376],
            "final_layer.adaln_proj.linear": [10752, 8],
        ]
        for index in 0 ..< 50 {
            for (name, shape) in attentionAndMLP {
                shapes["blocks.\(index).\(name)"] = shape
            }
            shapes["blocks.\(index).adaln_proj.linear"] = [96768, 8]
        }
        for index in 0 ..< 2 {
            for (name, shape) in attentionAndMLP {
                shapes["token_refiner.blocks.\(index).\(name)"] = shape
            }
        }
        return shapes
    }()
}

extension HubImportedAdapter {
    func folder(in project: URL) -> URL {
        project.appendingPathComponent(relativePath).deletingLastPathComponent()
    }

    func install(_ file: URL, into project: URL, restoring: Bool = false) throws {
        guard let target = ReferenceAssetPaths.confinedURL(
            relativePath: relativePath, in: project, requireExisting: false
        ) else { throw StudioError.message("The adapter destination is outside this project.") }
        let manager = FileManager.default
        let exists = manager.fileExists(atPath: target.path)
        if restoring, exists, try RunArtifacts.sha256(of: target) == source.sha256 { return }
        let folder = target.deletingLastPathComponent()
        try manager.createDirectory(at: folder, withIntermediateDirectories: true)
        let pending = folder.appendingPathComponent(".\(UUID().uuidString).partial")
        do {
            defer { try? manager.removeItem(at: pending) }
            try manager.copyItem(at: file, to: pending)
            guard try RunArtifacts.sha256(of: pending) == source.sha256 else {
                throw StudioError.message("The adapter differs from the imported Hugging Face bytes.")
            }
            try Task.checkCancellation()
            if restoring, exists {
                _ = try manager.replaceItemAt(target, withItemAt: pending)
            } else {
                try manager.moveItem(at: pending, to: target)
            }
        } catch {
            if !restoring { try? manager.removeItem(at: folder) }
            throw error
        }
    }
}
