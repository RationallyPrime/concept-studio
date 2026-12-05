import ConceptCore
import Foundation

/// Projects saved before the v4 Cockpit graph keep their controls under the old nodes' IDs. These moved to
/// MMH3Run (seed, CRF), MMH3Models (model files), the enhancement node 140 and H3ForgeGuidance (Sol, FETA, NAG).
enum H3CockpitControlMigration {
    static let renamed: [String: String] = [
        "29.value": "15.seed",
        "31.value": "15.crf",
        "37.suffix": "140.suffix",
        "41:117.unet_name": "41.unet_name",
        "41:117.weight_dtype": "41.weight_dtype",
        "41:114.clip_name": "41.clip_name",
        "41:114.type": "41.clip_type",
        "41:114.device": "41.clip_device",
        "41:115.vae_name": "41.video_vae",
        "41:116.vae_name": "41.audio_vae",
        "216:51.selection.tau": "300.sol_tau",
        "216:51.start_percent": "300.sol_start_percent",
        "216:51.end_percent": "300.sol_end_percent",
        "216:51.min_tokens": "300.sol_min_tokens",
        "216:51.extra_tokens": "300.sol_extra_tokens",
        "216:51.sink_conditioning": "300.sol_sink_conditioning",
        "217.feta_weight": "300.feta_weight",
        "217.feta_weight_per_frame": "300.feta_weight_per_frame",
        "217.feta_max_gain": "300.feta_max_gain",
        "217.feta_first_layer": "300.feta_first_layer",
        "217.feta_last_layer": "300.feta_last_layer",
        "217.start_percent": "300.feta_start_percent",
        "217.end_percent": "300.feta_end_percent",
        "218.mode": "300.nag_mode",
        "218.nag_scale": "300.nag_scale",
        "218.nag_alpha": "300.nag_alpha",
        "218.nag_tau": "300.nag_tau",
        "218.nag_sigma_end": "300.nag_sigma_end",
        "218.first_block": "300.nag_first_block",
        "218.last_block": "300.nag_last_block",
        "218.video_strength": "300.nag_video_strength",
        "218.audio_strength": "300.nag_audio_strength",
    ]

    private static let oldNodes = ["29", "31", "37", "41:114", "41:115", "41:116", "41:117", "216:51", "217", "218"]

    /// Carries the settings of a pre-v4 API export (an installed preset) onto the v4 nodes, creating them from
    /// `template` where the old export has none. Exports that already hold none of the old nodes are unchanged.
    static func migrate(export: JSONObject, template: (String) -> JSONValue?) -> JSONObject {
        guard oldNodes.contains(where: { export[$0] != nil }) else { return export }
        // v4 reuses some IDs for other nodes (192 was the RefMod bridge); those old nodes carry nothing over.
        var result = JSONObject(export.pairs.filter { id, node in
            template(id).map { $0.objectValue?["class_type"] == node.objectValue?["class_type"] } ?? true
        }.map { ($0.key, $0.value) })
        func set(_ id: String, _ input: String, _ value: JSONValue) {
            guard var node = result[id]?.objectValue ?? template(id)?.objectValue.map({ original in
                ["class_type": original["class_type"] ?? .null, "inputs": .object([:])]
            }) else { return }
            var inputs = node["inputs"]?.objectValue ?? [:]
            inputs[input] = value
            node["inputs"] = .object(inputs)
            result[id] = .object(node)
        }
        func split(_ id: String) -> (String, String)? {
            guard let dot = id.firstIndex(of: ".") else { return nil }
            return (String(id[..<dot]), String(id[id.index(after: dot)...]))
        }
        for (old, new) in renamed {
            guard let (oldNode, oldInput) = split(old), let (newNode, newInput) = split(new),
                  let value = export[oldNode]?.objectValue?["inputs"]?.objectValue?[oldInput],
                  H3CockpitGraph.link(value) == nil else { continue }
            set(newNode, newInput, value)
        }
        // The old graph ran Sol, FETA and NAG as separate nodes; any of them present means Guidance ran.
        if ["216:51", "217", "218"].contains(where: { export[$0] != nil }) {
            let sol = export["216:51"]?.objectValue?["inputs"]?.objectValue?["selection"]?.stringValue == "sol-attn"
            set("300", "sparse_attention", .string(sol ? "sol-attn" : "off"))
            set("300", "feta", .bool(export["217"] != nil))
            set("300", "nag", .bool(export["218"] != nil))
        }
        return result
    }

    /// Moves each saved value to its v4 ID; a value already saved under the v4 ID wins.
    static func migrate(_ edits: [String: JSONValue]) -> [String: JSONValue] {
        var result = edits
        for (old, new) in renamed {
            guard let value = result.removeValue(forKey: old) else { continue }
            if result[new] == nil { result[new] = value }
        }
        return result
    }
}
