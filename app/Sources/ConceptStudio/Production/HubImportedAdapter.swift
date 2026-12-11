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
        try validateWeights(header)
        var evidence = metadata.flatMap(modelValues)
        evidence += modelValues(.object(JSONObject(header.metadata.map { ($0.key, .string($0.value)) })))
        evidence += header.tensorNames
        let normalized = evidence.map { value in
            value.lowercased().replacingOccurrences(of: "-", with: "_").replacingOccurrences(of: " ", with: "_")
        }
        if normalized.contains(where: {
            $0.replacingOccurrences(of: "_", with: "").contains("h3image") || $0 == "image" || $0 == "image_only"
        }) {
            throw StudioError.message("This adapter targets H3 Image. Choose an H3 video adapter.")
        }
        var variants = Set<H3VideoVariant>()
        for value in normalized {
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
        var hasH3Pair = false
        for (key, shape) in weights {
            let normalized = key.lowercased()
            let adaLN = normalized.contains("adaln_proj") || normalized.contains("norm_out.linear")
                || normalized.contains("norm_out_linear")
            if adaLN, normalized.hasSuffix(".diff"), shape.count == 2, shape[1] != 8 {
                throw StudioError
                    .message("This AdaLN delta does not fit the pruned H3 checkpoint. Its input must be 8-wide.")
            }
            let mates = [(".lora_a.weight", ".lora_B.weight"), (".lora_down.weight", ".lora_up.weight")]
            guard let pair = mates.first(where: { normalized.hasSuffix($0.0) }) else { continue }
            if normalized.contains("time_embedder") {
                throw StudioError
                    .message("The adapter targets the full H3 time embedder, which the pruned checkpoint omits.")
            }
            if adaLN, shape.count == 2, shape[1] != 8 {
                throw StudioError.message(
                    "This adapter uses \(shape[1])-wide AdaLN weights. ConceptStudio's pruned H3 checkpoints require 8."
                )
            }
            let root = String(key.dropLast(pair.0.count))
            guard let output = weights[root + pair.1], shape.count == 2, output.count == 2,
                  shape[0] > 0, shape[1] > 0, output[0] > 0, output[1] == shape[0] else {
                throw StudioError.message("The adapter has a missing or incompatible LoRA weight pair for \(root).")
            }
            let h3Modules = ["qkv_proj", "out_proj", "adaln_proj", "mlp.fc1", "mlp.fc2", "mlp_fc1", "mlp_fc2"]
            if normalized.contains("blocks.") || normalized.contains("blocks_"),
               h3Modules.contains(where: normalized.contains) {
                hasH3Pair = true
            }
        }
        guard hasH3Pair else {
            throw StudioError.message("This file has no supported H3 LoRA weight pairs.")
        }
    }
}

extension HubImportedAdapter {
    func folder(in project: URL) -> URL {
        project.appendingPathComponent(relativePath).deletingLastPathComponent()
    }

    func install(_ file: URL, into project: URL) throws {
        guard let target = ReferenceAssetPaths.confinedURL(
            relativePath: relativePath, in: project, requireExisting: false
        ) else { throw StudioError.message("The adapter destination is outside this project.") }
        let manager = FileManager.default
        let folder = target.deletingLastPathComponent()
        let parent = folder.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let pending = parent.appendingPathComponent(".\(UUID().uuidString).partial")
        try manager.createDirectory(at: pending, withIntermediateDirectories: false)
        defer { try? manager.removeItem(at: pending) }
        let copy = pending.appendingPathComponent(target.lastPathComponent)
        try manager.copyItem(at: file, to: copy)
        guard try RunArtifacts.sha256(of: copy) == source.sha256 else {
            throw StudioError.message("The adapter differs from the imported Hugging Face bytes.")
        }
        try Task.checkCancellation()
        try manager.moveItem(at: pending, to: folder)
    }
}
