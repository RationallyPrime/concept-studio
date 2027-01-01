import ConceptCore
import Foundation
import SwiftUI

/// The variant named by each bundled speed weight is independent of a cast LoRA's training base.
extension ShotPlan {
    /// The RTX 5090 always renders with the Ref2VA model, with or without RefPacks.
    func speedAdvice(in graph: H3CockpitGraph, native: Bool = false) -> String? {
        let values = generationOverrides
        let selector = H3CockpitFieldAddress(node: "49", input: "preset")
        let weight = H3CockpitFieldAddress(node: "49", input: "preset.lora")
        let strength = H3CockpitFieldAddress(node: "49", input: "preset.strength")
        guard let path = graph.value(at: weight, overrides: values)?.stringValue,
              !path.isEmpty, path != "None", graph.value(at: strength, overrides: values)?.doubleValue != 0
        else { return nil }
        // Match the effective file, including saved and Custom selections, not the displayed preset title.
        let pinned: [(name: String, variant: H3VideoVariant)] = [
            ("Turbo 8-step", .fl2va), ("Pika Flex 6-step", .ref2va),
        ]
        let model = H3CockpitFieldAddress(node: "41", input: "unet_name")
        let checkpoint = native || h3Variant == .ref2va ? Self.referenceCheckpoint :
            graph.value(at: model, overrides: values)?.stringValue
        let target = checkpoint.flatMap { try? H3VideoVariant(checkpoint: $0) }
        guard let target, let speed = pinned.first(where: {
            graph.value(at: weight, overrides: [selector: .string($0.name)])?.stringValue == path
        }) else {
            return "Unknown speed fit for " + (path as NSString).lastPathComponent
                + ". Full 30-step leaves the speed adapter out."
        }
        guard target != speed.variant else { return nil }
        let alternative = pinned.first { $0.variant == target }?.name ?? "Full 30-step"
        return "\(speed.name) targets \(speed.variant.title). This shot uses \(target.title). "
            + "Try \(alternative) or choose Full 30-step to omit the speed adapter."
    }
}

struct ShotSpeedAdvice: View {
    let plan: ShotPlan
    let native: Bool

    var body: some View {
        if let graph = ShotAdvancedControls.graph, let message = plan.speedAdvice(in: graph, native: native) {
            Label(message, systemImage: "exclamationmark.triangle").font(.callout)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
