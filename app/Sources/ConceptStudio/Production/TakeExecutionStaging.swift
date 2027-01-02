import ConceptCore
import Foundation

extension TakeRequest {
    func draft(forGPU gpuID: String?) throws -> H3CockpitGraph.Draft {
        var draft = H3CockpitGraph.Draft(graph)
        let selector = H3CockpitFieldAddress(node: "50", input: "profile")
        guard let saved = draft.value(selector)?.stringValue, let gpuID else { return draft }
        guard let profile = CockpitPodInventory.profile(for: gpuID) else {
            throw StudioError.message("This render GPU has no verified H3 memory profile.")
        }
        if saved == profile { return draft }
        guard automaticVRAMProfile else {
            throw StudioError.message("The saved memory profile is " + saved + ". Choose " + profile + " for this GPU.")
        }
        try H3CockpitGraph.bundled().apply([selector: .string(profile)], to: &draft)
        return draft
    }
}
