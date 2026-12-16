import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

extension HubImportedAdapter {
    static let unsupportedICLoRAMessage =
        "This adapter is a conditioning-only IC-LoRA recipe (such as Ingredients, Layout, or Control) "
            + "that requires extra reference inputs and a dedicated workflow. "
            + "Import an ordinary LTX-2.5 identity LoRA instead."

    static func isLTX25Value(_ normalized: String) -> Bool {
        ["ltx_2.5", "ltx_2_5", "ltx2.5", "ltx2_5", "ltx25"].contains { normalized.contains($0) }
    }

    static func isOlderLTXValue(_ normalized: String) -> Bool {
        guard !isLTX25Value(normalized) else { return false }
        let markers = [
            "ltx_2.3", "ltx_2_3", "ltx2.3", "ltx2_3", "ltx23",
            "ltx_2.0", "ltx_2_0", "ltx2.0", "ltx2_0", "ltx20",
            "ltx_2_19b", "ltx2_19b", "ltx_2_dev", "ltx_2_distilled",
            "ltx_video", "ltxv_0", "ltx_0.9", "ltx_0_9",
        ]
        if markers.contains(where: normalized.contains) { return true }
        return normalized == "lightricks_ltx_2" || normalized == "ltx_2"
            || normalized.hasSuffix("_ltx_2")
            || normalized.contains("_ltx_2_")
            || normalized.hasPrefix("ltx_2_")
    }

    static func isH3VideoValue(_ normalized: String) -> Bool {
        ["minimax_h3", "h3_video", "h3_fl2va", "h3_ref2va", "fl2va", "ref2va"].contains { normalized.contains($0) }
    }

    /// Parses safetensors `__metadata__` into structured JSON, decoding JSON-encoded string entries when present.
    static func headerJSON(_ metadata: [String: String]) -> JSONValue {
        .object(JSONObject(metadata.map { key, value in
            let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") || trimmed.hasPrefix("["),
               let parsed = try? JSONValue(parsing: Data(trimmed.utf8)) {
                return (key, parsed)
            }
            return (key, .string(value))
        }))
    }

    /// Rejects LTX conditioning-only / IC-LoRA recipes (e.g. Ingredients, Layout-To-Render, Alpha-Gen,
    /// Clean-Plate, Canny/Depth/Pose) using structured metadata from both companion files and safetensors headers,
    /// plus official repo/file names (never scanning Hub owner namespaces or free-text triggers).
    static func rejectConditioningOnlyLTXAdapter(
        header: SafetensorsHeader.Parsed,
        metadata: [JSONValue],
        sourceRepo: String?,
        sourcePath: String?
    ) throws {
        let conditioningKeys = [
            "reference_downscale_factor", "ss_reference_downscale_factor",
            "reference_latents_dir", "reference_latents", "ic_lora", "in_context",
        ]
        for (rawKey, rawValue) in header.metadata {
            let normalizedKey = normalizeToken(rawKey)
            guard conditioningKeys.contains(where: normalizedKey.contains) else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !["", "0", "false", "none", "null"].contains(value) {
                throw StudioError.message(unsupportedICLoRAMessage)
            }
        }

        let sources = metadata + [headerJSON(header.metadata)]
        let repoName = sourceRepo.flatMap { repo -> String? in
            let parts = repo.split(separator: "/", maxSplits: 1)
            return parts.count == 2 ? String(parts[1]) : repo
        }
        let fileName = sourcePath.map { ($0 as NSString).lastPathComponent }
        let structuredFields = sources.flatMap(conditioningValues) + [repoName, fileName].compactMap(\.self)
        let normalized = structuredFields.map(normalizeToken)
        let icMarkers = [
            "ic_lora", "iclora", "in_context_lora", "in_context",
            "ic_lora_ingredients", "ltx_2.5_22b_ic_lora", "ltx_2_5_22b_ic_lora",
            "layout_to_render", "alpha_gen", "clean_plate",
            "union_control", "motion_track_control",
            "v2v_ic_lora", "a2a_ic_lora", "i2v_ic_lora", "t2v_ic_lora", "reference_latents",
        ]
        if normalized.contains(where: { value in icMarkers.contains(where: value.contains) }) {
            throw StudioError.message(unsupportedICLoRAMessage)
        }
        let explicitModeValues = sources.flatMap(conditioningModeValues).map(normalizeToken)
        let blockedModes: Set = [
            "ic_lora", "iclora", "in_context", "in_context_lora", "control", "controlnet",
            "depth", "canny", "pose", "layout", "layout_to_render", "ingredients",
            "alpha_gen", "clean_plate", "union_control", "motion_track_control",
        ]
        if explicitModeValues.contains(where: { mode in
            blockedModes.contains(mode) || mode.contains("ic_lora") || mode.contains("in_context")
        }) {
            throw StudioError.message(unsupportedICLoRAMessage)
        }
    }

    static func suggestedTrigger(file: URL, metadata: [JSONValue]) -> String {
        let fromCompanion = metadata.lazy.compactMap(extractTrigger).first { !$0.isEmpty }
        if let fromCompanion { return fromCompanion }
        guard let header = try? SafetensorsHeader.read(at: file) else { return "" }
        let object = JSONValue.object(JSONObject(header.metadata.map { ($0.key, .string($0.value)) }))
        return extractTrigger(object) ?? ""
    }

    static func hasLTX25WeightKeys(_ header: SafetensorsHeader.Parsed) -> Bool {
        header.tensorNames.contains { key in
            guard let root = stripLoRASuffix(key) else { return false }
            return ltx25RenderWeightNames[root] != nil
                || root.contains("transformer_blocks.")
                || root.contains("transformer_blocks_")
        }
    }

    /// Separate LTX-2.5 22B identity LoRA validator. Keeps H3 pruned-width validation completely separate.
    static func validateLTX25Weights(_ header: SafetensorsHeader.Parsed) throws {
        let weights = header.tensorShapes
        var checked = Set<String>()
        var targets = Set<String>()
        for key in weights.keys.sorted() where !checked.contains(key) {
            guard let pair = pairSuffixes.first(where: { key.hasSuffix($0.input) }) else { continue }
            let root = String(key.dropLast(pair.input.count))
            let target = try ltx25Target(root)
            let outputKey = root + pair.output
            guard let input = weights[key], let output = weights[outputKey], input.count == 2, output.count == 2,
                  input[0] > 0, output[1] == input[0] else {
                throw StudioError.message(
                    "The LTX-2.5 adapter has a missing or incompatible LoRA weight pair for \(root)."
                )
            }
            try validateLTX25Shape([output[0], input[1]], expected: target.shape, root: root)
            guard targets.insert(target.name).inserted else {
                throw StudioError.message("The LTX-2.5 adapter contains multiple LoRA updates for \(target.name).")
            }
            checked.formUnion([key, outputKey])
            if let alpha = weights[root + ".alpha"], alpha.isEmpty || alpha == [1] {
                checked.insert(root + ".alpha")
            }
        }
        for key in weights.keys.sorted() where !checked.contains(key) {
            guard key.hasSuffix(".diff"), let shape = weights[key] else {
                throw StudioError.message("This LTX-2.5 adapter contains an unsupported LoRA tensor (\(key)).")
            }
            let root = String(key.dropLast(".diff".count))
            let target = try ltx25Target(root)
            try validateLTX25Shape(shape, expected: target.shape, root: root)
            guard targets.insert(target.name).inserted else {
                throw StudioError.message("The LTX-2.5 adapter contains multiple LoRA updates for \(target.name).")
            }
        }
        guard !targets.isEmpty else {
            throw StudioError.message("This file has no supported LTX-2.5 LoRA weight pairs.")
        }
    }

    private static func validateLTX25Shape(_ shape: [Int], expected: [Int], root: String) throws {
        guard shape == expected else {
            throw StudioError.message("LTX-2.5 (22B) expects \(expected) for \(root), but found \(shape).")
        }
    }

    private static func ltx25Target(_ root: String) throws -> (name: String, shape: [Int]) {
        guard let name = ltx25RenderWeightNames[root], let shape = ltx25WeightShapes[name] else {
            throw StudioError.message("LTX-2.5 (22B) has no supported model-only LoRA target named \(root).")
        }
        return (name, shape)
    }

    private static func conditioningValues(_ value: JSONValue) -> [String] {
        if let elements = value.arrayValue { return elements.flatMap(conditioningValues) }
        guard let object = value.objectValue else { return [] }
        let fields: Set = [
            "base_model", "base_model_name_or_path", "model_name", "model_type", "model_variant",
            "training_mode", "lora_type", "adapter_type", "conditioning", "conditioning_type",
            "control_type", "task", "tags", "target_model", "recipe",
            "ss_training_mode", "ss_lora_type", "ss_adapter_type", "ss_conditioning_type", "ss_control_type",
            "reference_downscale_factor", "ss_reference_downscale_factor", "reference_latents_dir",
        ]
        return object.pairs.flatMap { key, child in
            let lowered = key.lowercased()
            if lowered.contains("reference_downscale_factor") || lowered.contains("reference_latents") {
                if let text = child.stringValue, !["", "0", "false", "none", "null"].contains(text.lowercased()) {
                    return ["ic_lora"]
                }
                if let number = child.doubleValue, number > 0 { return ["ic_lora"] }
                if child.boolValue == true { return ["ic_lora"] }
            }
            if fields.contains(lowered) {
                if let text = child.stringValue { return [text] }
                return child.arrayValue?.compactMap(\.stringValue) ?? conditioningValues(child)
            }
            return conditioningValues(child)
        }
    }

    private static func conditioningModeValues(_ value: JSONValue) -> [String] {
        if let elements = value.arrayValue { return elements.flatMap(conditioningModeValues) }
        guard let object = value.objectValue else { return [] }
        let fields: Set = [
            "training_mode", "lora_type", "adapter_type", "conditioning", "conditioning_type", "control_type",
            "ss_training_mode", "ss_lora_type", "ss_adapter_type", "ss_conditioning_type", "ss_control_type",
            "task", "recipe",
        ]
        return object.pairs.flatMap { key, child in
            if fields.contains(key.lowercased()) {
                if let text = child.stringValue { return [text] }
                return child.arrayValue?.compactMap(\.stringValue) ?? conditioningModeValues(child)
            }
            return conditioningModeValues(child)
        }
    }

    private static func extractTrigger(_ value: JSONValue) -> String? {
        guard let object = value.objectValue else { return nil }
        if let list = object["triggers"]?.arrayValue?.compactMap(\.stringValue)
            .map({ $0.trimmingCharacters(in: .whitespacesAndNewlines) }).filter({ !$0.isEmpty }),
           !list.isEmpty {
            return list.joined(separator: " ")
        }
        for key in ["trigger_word", "trigger", "instance_prompt", "ss_trigger_word", "triggers"] {
            if let text = object[key]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
                return text
            }
        }
        for nested in ["lora", "data", "model"] {
            if let child = object[nested], let found = extractTrigger(child), !found.isEmpty {
                return found
            }
        }
        return nil
    }

    /// Supported key prefixes accepted by ComfyUI's `LoraLoaderModelOnly` for LTX-2.5 22B transformer LoRAs.
    private static let ltx25RenderWeightNames: [String: String] = Dictionary(
        uniqueKeysWithValues: ltx25WeightShapes.keys.flatMap { name in
            let underscored = name.replacingOccurrences(of: ".", with: "_")
            return [
                (name, name),
                ("diffusion_model." + name, name),
                ("transformer." + name, name),
                ("model.diffusion_model." + name, name),
                ("base_model.model." + name, name),
                ("base_model.model.diffusion_model." + name, name),
                ("lora_unet_" + underscored, name),
            ]
        }
    )

    /// LTX-2.5 22B joint audio-video DiT linear target shapes (48 transformer blocks, video 4096, audio 2048).
    private static let ltx25WeightShapes: [String: [Int]] = {
        let blockModules: [String: [Int]] = [
            "attn1.to_q": [4096, 4096], "attn1.to_k": [4096, 4096],
            "attn1.to_v": [4096, 4096], "attn1.to_out.0": [4096, 4096],
            "attn1.to_gate_logits": [32, 4096],
            "attn2.to_q": [4096, 4096], "attn2.to_k": [4096, 4096],
            "attn2.to_v": [4096, 4096], "attn2.to_out.0": [4096, 4096],
            "attn2.to_gate_logits": [32, 4096],
            "ff.net.0.proj": [16384, 4096], "ff.net.2": [4096, 16384],
            "audio_attn1.to_q": [2048, 2048], "audio_attn1.to_k": [2048, 2048],
            "audio_attn1.to_v": [2048, 2048], "audio_attn1.to_out.0": [2048, 2048],
            "audio_attn1.to_gate_logits": [32, 2048],
            "audio_attn2.to_q": [2048, 2048], "audio_attn2.to_k": [2048, 2048],
            "audio_attn2.to_v": [2048, 2048], "audio_attn2.to_out.0": [2048, 2048],
            "audio_attn2.to_gate_logits": [32, 2048],
            "audio_ff.net.0.proj": [8192, 2048], "audio_ff.net.2": [2048, 8192],
            "audio_to_video_attn.to_q": [2048, 4096], "audio_to_video_attn.to_k": [2048, 2048],
            "audio_to_video_attn.to_v": [2048, 2048], "audio_to_video_attn.to_out.0": [4096, 2048],
            "audio_to_video_attn.to_gate_logits": [32, 4096],
            "video_to_audio_attn.to_q": [2048, 2048], "video_to_audio_attn.to_k": [2048, 4096],
            "video_to_audio_attn.to_v": [2048, 4096], "video_to_audio_attn.to_out.0": [2048, 2048],
            "video_to_audio_attn.to_gate_logits": [32, 2048],
        ]
        var shapes: [String: [Int]] = [:]
        shapes.reserveCapacity(48 * blockModules.count)
        for index in 0 ..< 48 {
            for (module, shape) in blockModules {
                shapes["transformer_blocks.\(index).\(module)"] = shape
            }
        }
        return shapes
    }()
}
