import Foundation
import PrevisCore

/// Where something is in a film, as the tools name it. What the film's Undo saves is a `FilmPart`; the rest of these
/// can only be read or looked at.
enum FilmAddress: Equatable {
    case script
    case passage(String)
    case world
    /// A character, location or artifact, one of its appearances, or a piece of the film's own material.
    case worldItem(UUID)
    case scene(SceneID)
    case shot(SceneID, ShotID)
    /// The pictures of everything a shot uses.
    case references(SceneID, ShotID)
    case blocking(SceneID, ShotID)
    case take(SceneID, ShotID, UUID)
    /// One use of a shot in the cut.
    case placement(SceneID, UUID)
    case costs
    case part(FilmPart)

    var address: String {
        switch self {
        case .script: "script"
        case let .passage(id): "script/\(id)"
        case .world: "world"
        case let .worldItem(id): "world/\(id.uuidString)"
        case let .scene(scene): "scenes/\(scene)"
        case let .shot(scene, shot): "scenes/\(scene)/shots/\(shot)"
        case let .references(scene, shot): Self.shot(scene, shot).address + "/references"
        case let .blocking(scene, shot): Self.shot(scene, shot).address + "/blocking"
        case let .take(scene, shot, take): Self.shot(scene, shot).address + "/takes/\(take.uuidString)"
        case let .placement(scene, id): FilmPart.cut(scene).address + "/\(id.uuidString)"
        case .costs: "costs"
        case let .part(part): part.address
        }
    }

    init(_ address: String) throws {
        let parts = address.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        let found: Self? = switch (parts.first, parts.count) {
        case ("script", 1): .script
        case ("script", 2) where parts[1] != "links": .passage(parts[1])
        case ("world", 1): .world
        case ("world", 2): UUID(uuidString: parts[1]).map(Self.worldItem)
        case ("scenes", 2): .scene(parts[1])
        case ("scenes", 4) where parts[2] == "shots": .shot(parts[1], parts[3])
        case ("scenes", 4) where parts[2] == "cut": UUID(uuidString: parts[3]).map { .placement(parts[1], $0) }
        case ("scenes", 5) where parts[4] == "references": .references(parts[1], parts[3])
        case ("scenes", 5) where parts[4] == "blocking": .blocking(parts[1], parts[3])
        case ("scenes", 6): UUID(uuidString: parts[5]).map { .take(parts[1], parts[3], $0) }
        case ("costs", 1): .costs
        default: FilmPart(address: address).map(Self.part)
        }
        guard let found, found.address.caseInsensitiveCompare(address) == .orderedSame else {
            throw StudioError.message(
                "There is nothing at “\(address)”. Use an address that read gave you, such as scenes/<scene>."
            )
        }
        self = found
    }
}
