import Foundation

extension H3CockpitField {
    /// Picker tags keep the server's original option while the user sees a readable label.
    func optionTitle(_ option: String) -> String {
        if kind == .modelFile {
            return ["(none)", "none", "None"].contains(option) ? "None" : option
        }
        guard kind == .choice || kind == .stage else { return option }
        if kind == .stage, let stage = H3CockpitGraph.Stage(rawValue: option) { return stage.title }
        if let title = Self.choiceLabels[option] { return title }
        if option.hasPrefix("HIGHBITRATE_") {
            return "High bitrate · " + String(option.dropFirst("HIGHBITRATE_".count)).capitalized
        }
        if option.contains("_") {
            return option.split(separator: "_").map { word in
                Self.acronyms[String(word)] ?? word.capitalized
            }.joined(separator: " ")
        }
        guard let first = option.first else { return "Choose…" }
        if option.allSatisfy(\.isUppercase) { return option.capitalized }
        return first.uppercased() + option.dropFirst()
    }

    private static let acronyms = [
        "cfg": "CFG", "pp": "++", "dpm": "DPM", "dpmpp": "DPM++", "sde": "SDE", "gpu": "GPU",
        "cpu": "CPU", "fp8": "FP8", "fp16": "FP16", "int8": "INT8", "cuda": "CUDA", "sgm": "SGM",
        "ddim": "DDIM", "kv": "KV", "e4m3fn": "E4M3FN", "e5m2": "E5M2", "2m": "2M", "2s": "2S",
    ]
    private static let choiceLabels = [
        "error": "Stop with an error", "skip": "Keep", "replace": "Replace", "off": "Off",
        "fixed": "Keep current value", "increment": "Increase by one", "decrement": "Decrease by one",
        "randomize": "Pick a random value", "generate": "Generate new takes", "reroll last": "Redo the last take",
        "auto": "Automatic", "default": "Use model default", "relay": "Continue from the previous shot",
        "one take": "One continuous take", "video shots": "Video shots", "cpu": "CPU",
        "flex_sliding": "Sliding window", "dense": "Full attention", "sol-attn": "Sol attention",
        "sla": "SLA", "vsa": "VSA", "exact_kv": "Exact keys and values",
        "exact_kv_and_rows": "Exact keys, values and rows", "faithful_selective": "Faithful selective guidance",
        "h264": "H.264", "h265": "H.265", "prores": "Apple ProRes", "xhigh": "Extra high",
        "max": "Maximum", "sigmoid": "S-curve", "tanh": "Hyperbolic tangent", "HLG": "HLG", "PQ": "PQ",
        "None": "None", "H3": "H3", "LTXV": "LTXV", "concept_at_start": "Strongest at the start",
        "concept_at_middle": "Strongest in the middle", "concept_at_end": "Strongest at the end",
        "concept_at_ends": "Strongest at both ends", "local (Lilith on vLLM)": "Local writer on the pod",
        "none (bf16)": "Full precision (BF16)", "mkl": "Monge–Kantorovich colour transfer",
        "hm": "Histogram matching", "reinhard": "Reinhard colour transfer", "mvgd": "Multivariate Gaussian",
        "hm-mvgd-hm": "Histogram + Gaussian + histogram", "hm-mkl-hm": "Histogram + MKL + histogram",
        "lab": "Lab colour transfer", "adain": "Adaptive instance normalization", "sd3": "Stable Diffusion 3",
        "gpt-image-2.6-sunburst": "GPT Image 2.6 Sunburst", "gpt-image-2.6-flare": "GPT Image 2.6 Flare",
    ]
}

extension H3CockpitRun {
    var writerSummary: String {
        let hosted = value(forID: "127.backend")?.stringValue == "OpenRouter"
        let repo = value(forID: "127.download_repo")?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let model = hosted ? value(forID: "127.openrouter_model")?.stringValue :
            (repo?.isEmpty == false ? repo : value(forID: "127.model")?.stringValue)
        let explicit = value(forID: "127.explicit")?.boolValue == true ? "on" : "off"
        let writer = hosted ? "OpenRouter writer" : "Local writer"
        return [writer, model ?? "Unspecified model", "Explicit mode " + explicit].joined(separator: " · ")
    }
}
