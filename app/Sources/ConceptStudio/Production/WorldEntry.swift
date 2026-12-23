import ConceptCore
import Foundation
import ShotsMedia

/// A Character, Location or Artifact, with the appearances a scene or shot can choose from.
///
/// Each appearance is a `ProductionAsset` with its own permanent slug. Shots, RefPacks and prompts bind to that
/// slug, so they need no knowledge of the entry around it.
struct WorldEntry: Identifiable, Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable {
        case character, location, artifact

        /// Nil for a style, movement clip, sound or loose reference. Those are the film's material, not canon.
        init?(role: ReferenceAssetRole) {
            switch role {
            case .character, .subject: self = .character
            case .location: self = .location
            case .item, .outfit: self = .artifact
            case .style, .reference, .video, .motion, .audio: return nil
            }
        }
    }

    let id: UUID
    let kind: Kind
    /// Never empty: an entry is created with its first appearance.
    private(set) var appearances: [ProductionAsset]

    /// An entry shares its first appearance's identity, so a project saved before entries existed always
    /// converts to the same IDs.
    init?(_ first: ProductionAsset) {
        guard let kind = Kind(role: first.role) else { return nil }
        id = first.id
        self.kind = kind
        appearances = [first]
    }

    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        id = try box.decode(UUID.self, forKey: .id)
        kind = try box.decode(Kind.self, forKey: .kind)
        appearances = try box.decode([ProductionAsset].self, forKey: .appearances)
        guard !appearances.isEmpty, appearances.allSatisfy({ Kind(role: $0.role) == kind }) else {
            throw DecodingError.dataCorruptedError(
                forKey: .appearances, in: box, debugDescription: "A World entry needs appearances of its own kind."
            )
        }
    }

    /// The name every appearance shares. Prompts use it, so “Amara” stays Amara in any cloak.
    var name: String {
        appearances[0].name
    }

    /// Updates an appearance this entry already has. A new name applies to the whole entry.
    mutating func update(_ appearance: ProductionAsset) throws {
        guard let index = appearances.firstIndex(where: { $0.id == appearance.id }),
              Kind(role: appearance.role) == kind else {
            throw StudioError.message("This appearance no longer matches its entry.")
        }
        try requireFreeName(appearance)
        appearances[index] = appearance
        rename(appearance.name)
    }

    mutating func add(_ appearance: ProductionAsset) throws {
        guard Kind(role: appearance.role) == kind else {
            throw StudioError.message("Add this to an entry of the same kind.")
        }
        try requireFreeName(appearance)
        appearances.append(appearance)
        rename(name)
    }

    private func requireFreeName(_ appearance: ProductionAsset) throws {
        guard let title = appearance.appearance else { return }
        guard !appearances.contains(where: {
            $0.id != appearance.id && $0.appearance?.localizedCaseInsensitiveCompare(title) == .orderedSame
        }) else { throw StudioError.message("“\(name)” already has an appearance called “\(title)”.") }
    }

    /// The same entry with each appearance changed in a way that keeps its identity, name and kind.
    func mapAppearances(_ change: (ProductionAsset) throws -> ProductionAsset) rethrows -> Self {
        var copy = self
        copy.appearances = try appearances.map(change)
        return copy
    }

    func including(_ others: [ProductionAsset]) -> Self {
        var copy = self
        copy.appearances += others
        copy.rename(name)
        return copy
    }

    /// An entry always keeps one appearance.
    func leavingOut(_ ids: Set<UUID>) -> Self {
        var copy = self
        copy.appearances.removeAll { ids.contains($0.id) }
        return copy.appearances.isEmpty ? self : copy
    }

    private mutating func rename(_ name: String) {
        for index in appearances.indices {
            appearances[index].name = name
        }
    }
}
