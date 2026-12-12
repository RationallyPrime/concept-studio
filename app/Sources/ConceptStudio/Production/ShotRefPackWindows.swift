import Foundation
import PrevisCore
import ShotsMedia

struct TakeRefPackWindow: Codable, Equatable {
    let beatLabels: [String]
    let labels: [String]
    let referenceTokens: Int
    let targetTokens: Int
    let budgetTokens: Int

    var totalTokens: Int {
        referenceTokens + targetTokens
    }
}

extension ShotReferenceMap.Group {
    var windowLabels: [String] {
        [subjectTag, roleAlias].compactMap(\.self) + tags
    }
}

extension ShotPlan {
    /// This is the no-reference window allowance on the same canvas. The selected RefPack
    /// rows spend from it along with the generated video and audio rows.
    static func refPackWindows(
        _ references: ShotReferenceMap,
        prompts: [String],
        timing: ShotWindowTiming,
        canvas: ShotCanvas,
        stagger: Bool,
        capLatents: Int = windowCapLatents
    ) -> [TakeRefPackWindow] {
        let tags = prompts.map { text in
            Set(text.matches(of: /<[^<>\n]+>/).map { $0.output.lowercased() })
        }
        let groups = references.groups
        let companions = Dictionary(grouping: groups.indices) { groups[$0].slug }
        var own = Array(repeating: Set<Int>(), count: prompts.count)
        for members in companions.values {
            let labels = members.flatMap { groups[$0].windowLabels }.map { $0.lowercased() }
            let uses = tags.indices.filter { !tags[$0].isDisjoint(with: labels) }
            for index in uses.isEmpty ? Array(tags.indices) : uses {
                own[index].formUnion(members)
            }
        }
        let neighbors = overlappingWindows(timing, stagger: stagger)
        let generated = targetWindowTokens(timing.windowLatents, canvas: canvas)
        let allowance = targetWindowTokens(capLatents, canvas: canvas)
        return own.indices.map { index in
            var kept = own[index]
            for neighbor in neighbors[index] {
                kept.formUnion(own[neighbor])
            }
            let selected = kept.sorted().map { groups[$0] }
            return TakeRefPackWindow(
                beatLabels: own[index].sorted().flatMap { groups[$0].tags },
                labels: selected.flatMap(\.tags),
                referenceTokens: selected.reduce(0) { $0 + ($1.windowTokens ?? 0) },
                targetTokens: generated,
                budgetTokens: allowance
            )
        }
    }

    private static func targetWindowTokens(_ latents: Int, canvas: ShotCanvas) -> Int {
        // Five H3 ticks decode to 17 frames. Allow the longest cadence residue
        // and a rounding tick for a window that starts between audio samples.
        let frames = latents / 5 * 17 + latents % 5 * 4
        let audio = (frames * 5 + 2) / 3 + 1
        return latents * (canvas.width / 32) * (canvas.height / 32) + audio * 2
    }
}
