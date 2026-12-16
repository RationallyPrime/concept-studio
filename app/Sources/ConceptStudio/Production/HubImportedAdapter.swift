import ConceptCore
import Foundation
import PrevisCore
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

enum HubAdapterVariant: String, Codable, CaseIterable, Identifiable, Sendable {
    case fl2va
    case ref2va
    case ltx25 = "ltx-2.5"

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .fl2va: "FL2VA"
        case .ref2va: "Ref2VA"
        case .ltx25: "LTX-2.5"
        }
    }

    var displayLabel: String {
        switch self {
        case .fl2va: "H3 video · FL2VA"
        case .ref2va: "H3 video · Ref2VA"
        case .ltx25: "LTX-2.5 identity"
        }
    }

    var renderModel: ShotRenderModel {
        self == .ltx25 ? .ltx25 : .h3
    }

    var h3Variant: H3VideoVariant? {
        switch self {
        case .fl2va: .fl2va
        case .ref2va: .ref2va
        case .ltx25: nil
        }
    }

    init(h3Variant: H3VideoVariant) {
        self = h3Variant == .fl2va ? .fl2va : .ref2va
    }

    static func choices(for model: ShotRenderModel?) -> [Self] {
        switch model {
        case .h3: [.fl2va, .ref2va]
        case .ltx25: [.ltx25]
        case nil: allCases
        }
    }
}

struct HubImportedAdapter: Codable, Equatable, Identifiable, Sendable {
    struct Inspection: Equatable, Sendable {
        let model: ShotRenderModel
        let variant: HubAdapterVariant?
    }

    let id: UUID
    let source: HubArtifactOrigin
    let variant: HubAdapterVariant
    let trigger: String

    init(id: UUID, source: HubArtifactOrigin, variant: HubAdapterVariant, trigger: String) {
        self.id = id
        self.source = source
        self.variant = variant
        self.trigger = trigger
    }

    init(id: UUID, source: HubArtifactOrigin, variant: H3VideoVariant, trigger: String) {
        self.init(id: id, source: source, variant: HubAdapterVariant(h3Variant: variant), trigger: trigger)
    }

    var name: String {
        (source.path as NSString).lastPathComponent
    }

    var relativePath: String {
        ".conceptstudio/adapters/\(id.uuidString)/\(name)"
    }

    var renderModel: ShotRenderModel {
        variant.renderModel
    }

    var h3Variant: H3VideoVariant? {
        variant.h3Variant
    }

    func isCompatible(with model: ShotRenderModel) -> Bool {
        variant.renderModel == model
    }

    static func inspect(_ file: URL, metadata: [JSONValue]) throws -> HubAdapterVariant? {
        try inspectAdapter(file, metadata: metadata, sourceRepo: nil, sourcePath: nil).variant
    }

    static func inspectAdapter(
        _ file: URL,
        metadata: [JSONValue],
        sourceRepo: String? = nil,
        sourcePath: String? = nil
    ) throws -> Inspection {
        let header = try SafetensorsHeader.read(at: file)
        try rejectConditioningOnlyAdapter(
            header: header, metadata: metadata, sourceRepo: sourceRepo, sourcePath: sourcePath
        )
        var evidence = metadata.flatMap(modelValues)
        evidence += modelValues(.object(JSONObject(header.metadata.map { ($0.key, .string($0.value)) })))
        let normalized = evidence.map(Self.normalizeToken)

        if normalized.contains(where: {
            $0.replacingOccurrences(of: "_", with: "").contains("h3image")
                || ["image", "image_only", "text_to_image", "image_to_image"].contains($0)
        }) {
            throw StudioError.message("This adapter targets H3 Image. Choose an H3 video or LTX-2.5 identity adapter.")
        }
        if normalized.contains(where: Self.isOlderLTXValue) {
            throw StudioError.message(
                "This adapter targets an older LTX model version instead of LTX-2.5. "
                    + "Choose an LTX-2.5 identity adapter or an H3 video adapter."
            )
        }
        if normalized.contains(where: { value in
            [
                "stable_diffusion", "sdxl", "sd_1_5", "sd15", "sd3", "flux",
                "wan2", "wan_2", "qwen_image", "z_image", "krea", "hunyuan", "mochi", "cogvideo", "cosmos",
            ].contains(where: value.contains)
        }) {
            throw StudioError.message(
                "The adapter's model metadata identifies an unsupported model family. "
                    + "Choose an H3 video or LTX-2.5 identity adapter."
            )
        }

        let mentionsLTX25 = normalized.contains(where: Self.isLTX25Value)
        let mentionsH3 = normalized.contains(where: Self.isH3VideoValue)
        var h3Variants = Set<H3VideoVariant>()
        for value in normalized + header.tensorNames.map({ $0.lowercased() }) {
            if value.contains("fl2va") { h3Variants.insert(.fl2va) }
            if value.contains("ref2va") || value.contains("transformer_ref") { h3Variants.insert(.ref2va) }
        }

        let hasLTXKeys = hasLTX25WeightKeys(header)
        let hasH3Keys = hasH3WeightKeys(header)
        if hasLTXKeys, hasH3Keys {
            throw StudioError.message("This file mixes H3 and LTX-2.5 LoRA targets and cannot be loaded.")
        }
        if hasLTXKeys {
            guard !mentionsH3, h3Variants.isEmpty else {
                throw StudioError.message(
                    "The adapter's model metadata identifies H3, which conflicts with its LTX-2.5 weights."
                )
            }
            try validateLTX25Weights(header)
            return Inspection(model: .ltx25, variant: mentionsLTX25 ? .ltx25 : nil)
        }

        guard !mentionsLTX25 else {
            throw StudioError.message(
                "The adapter's model metadata identifies LTX-2.5, which conflicts with its weights."
            )
        }
        try validateH3Weights(header)
        let detected = h3Variants.count == 1 ? h3Variants.first.map(HubAdapterVariant.init(h3Variant:)) : nil
        return Inspection(model: .h3, variant: detected)
    }

    static func normalizeToken(_ value: String) -> String {
        value.lowercased()
            .replacingOccurrences(of: "-", with: "_")
            .replacingOccurrences(of: " ", with: "_")
            .replacingOccurrences(of: "/", with: "_")
    }

    static func modelValues(_ value: JSONValue) -> [String] {
        if let elements = value.arrayValue { return elements.flatMap(modelValues) }
        guard let object = value.objectValue else { return [] }
        let fields: Set = [
            "base_model", "base_model_name_or_path", "model_family", "model_type", "model_variant", "partition",
            "variant", "arch", "ss_base_model_version", "ss_sd_model_name", "modelspec.architecture", "name_or_path",
            "pipeline_tag",
            "model_name", "checkpoint", "model", "target_model", "model_path",
        ]
        return object.pairs.flatMap { key, child in
            if fields.contains(key.lowercased()) {
                if let value = child.stringValue { return [value] }
                return child.arrayValue?.compactMap(\.stringValue) ?? modelValues(child)
            }
            return modelValues(child)
        }
    }

    private static func hasH3WeightKeys(_ header: SafetensorsHeader.Parsed) -> Bool {
        header.tensorNames.contains { key in
            guard let root = stripLoRASuffix(key) else { return false }
            return renderWeightNames[root] != nil
        }
    }

    /// Separate H3 pruned-width validator (including the 8-wide AdaLN check). Never shared with LTX-2.5.
    private static func validateH3Weights(_ header: SafetensorsHeader.Parsed) throws {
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
            try validateH3Shape([output[0], input[1]], expected: target.shape, root: root)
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
            try validateH3Shape(shape, expected: prunedTarget(root).shape, root: root)
        }
        guard !targets.isEmpty else { throw StudioError.message("This file has no supported H3 LoRA weight pairs.") }
    }

    /// These suffixes are accepted by the render pod's ComfyUI LoRA loader.
    static let pairSuffixes = [
        (input: ".lora_A.weight", output: ".lora_B.weight"),
        (input: ".lora_down.weight", output: ".lora_up.weight"),
        (input: "_lora.down.weight", output: "_lora.up.weight"),
        (input: ".lora.down.weight", output: ".lora.up.weight"),
        (input: ".lora_A", output: ".lora_B"),
        (input: ".lora_linear_layer.down.weight", output: ".lora_linear_layer.up.weight"),
        (input: ".lora_A.default.weight", output: ".lora_B.default.weight"),
    ]

    static func stripLoRASuffix(_ key: String) -> String? {
        for pair in pairSuffixes {
            if key.hasSuffix(pair.input) { return String(key.dropLast(pair.input.count)) }
            if key.hasSuffix(pair.output) { return String(key.dropLast(pair.output.count)) }
        }
        if key.hasSuffix(".diff") { return String(key.dropLast(".diff".count)) }
        if key.hasSuffix(".alpha") { return String(key.dropLast(".alpha".count)) }
        return nil
    }

    private static func validateH3Shape(_ shape: [Int], expected: [Int], root: String) throws {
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

    private static let renderWeightNames: [String: String] = Dictionary(uniqueKeysWithValues: prunedWeightShapes.keys
        .flatMap { name in
            [
                (name, name),
                ("diffusion_model." + name, name),
                ("lora_unet_" + name.replacingOccurrences(of: ".", with: "_"), name),
            ]
        })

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
