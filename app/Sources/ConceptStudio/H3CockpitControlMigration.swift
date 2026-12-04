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
