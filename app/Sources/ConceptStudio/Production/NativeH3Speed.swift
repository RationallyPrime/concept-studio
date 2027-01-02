import ConceptCore
import Foundation
import PrevisCore

/// The worker runs these three presets. Custom takes any number of steps it accepts.
struct NativeH3Speed: Equatable {
    enum Preset: String {
        case full = "Full 30-step", pika = "Pika Flex 6-step", custom = "Custom"
    }

    let preset: Preset
    let steps: Int
    private let settings: JSONObject

    var title: String {
        switch preset {
        case .full: "30 steps"
        case .pika: preset.rawValue
        case .custom: "Custom · \(steps) steps"
        }
    }

    var sampling: String {
        switch settings["sampler"]?.stringValue {
        case "lcm": "LCM / Simple"
        case "euler": "Euler / Simple"
        default: "ER SDE / SGM Uniform"
        }
    }

    /// On twelve of these 30 steps the worker reuses what the middle of the model added on the last complete step.
    /// Shorter schedules and the speed adapter calculate everything.
    var reusesMiddleBlocks: Bool {
        preset != .pika && steps == 30 && sampling == "ER SDE / SGM Uniform"
    }

    /// Start from the same Cockpit preset as the worker, then apply what the director set.
    init?(plan: ShotPlan) {
        let prefix = "49.preset."
        guard let preset = Preset(rawValue: plan.controls["49.preset"]?.stringValue ?? Preset.full.rawValue),
              var settings = try? ShotPlan.graph().choiceDefaults(
                  at: .init(node: "49", input: "preset"), choice: preset.rawValue
              ) else { return nil }
        if preset == .full {
            settings["sampler"] = .string("er_sde")
            settings["scheduler"] = .string("sgm_uniform")
        }
        for (key, value) in plan.controls where key.hasPrefix(prefix) {
            settings[String(key.dropFirst(prefix.count))] = value
        }
        self.init(preset: preset, settings: settings)
    }

    init?(graph: H3CockpitGraph.Draft) {
        guard let preset = graph.input("49", "preset")?.stringValue.flatMap(Preset.init),
              let recipe = try? ShotPlan.graph().choiceDefaults(
                  at: .init(node: "49", input: "preset"), choice: preset.rawValue
              ) else { return nil }
        var settings = recipe
        for name in Set(recipe.pairs.map(\.0)).union(["lora", "strength", "shift_video", "shift_audio", "sigmas"]) {
            if let value = graph.input("49", "preset." + name) { settings[name] = value }
        }
        self.init(preset: preset, settings: settings)
    }

    /// The same rules as `speed_adapter` in `pod/render/h3_speed.py`.
    private init?(preset: Preset, settings: JSONObject) {
        guard let steps = settings["steps"]?.intValue, (1 ... 30).contains(steps) else { return nil }
        if preset == .pika {
            let recipe = try? ShotPlan.graph().choiceDefaults(
                at: .init(node: "49", input: "preset"), choice: preset.rawValue
            )
            guard settings == recipe else { return nil }
        } else {
            let pair = [settings["sampler"]?.stringValue, settings["scheduler"]?.stringValue]
            guard preset == .custom || steps == 30,
                  pair == ["er_sde", "sgm_uniform"] || pair == ["euler", "simple"],
                  ["", "None"].contains(settings["lora"]?.stringValue ?? "None"),
                  (settings["sigmas"]?.stringValue ?? "").isEmpty,
                  settings["shift_video"]?.doubleValue ?? 12 == 12,
                  settings["shift_audio"]?.doubleValue ?? 3 == 3 else { return nil }
        }
        self.preset = preset
        self.steps = steps
        self.settings = settings
    }

    func apply(to graph: inout H3CockpitGraph.Draft) {
        for name in ["sampler", "scheduler"] {
            if let value = settings[name] { graph.set("49", "preset." + name, value) }
        }
    }

    func matches(_ graph: H3CockpitGraph.Draft) -> Bool {
        guard let other = Self(graph: graph) else { return false }
        return other.preset == preset && other.steps == steps && other.sampling == sampling
    }

    static func validateNativeSubmission(_ nodes: JSONObject) throws {
        let graph = H3CockpitGraph.Draft(nodes)
        guard let speed = Self(graph: graph),
              let width = graph.input("18", "aspect_ratio.width")?.intValue,
              let height = graph.input("18", "aspect_ratio.height")?.intValue,
              let frames = graph.input("71", "frames_per_shot")?.intValue,
              // The saved graph names its RefPacks but not their size. `prepare` has already counted them.
              NativeH3Shot(
                  canvas: .init(width: width, height: height), frames: frames, references: 0,
                  referenceTokens: 0, visionRows: 0, speed: speed
              ) != nil else {
            throw RunPodServerless.SubmissionRejected(detail: "Review the speed settings for the native worker.")
        }
    }
}
