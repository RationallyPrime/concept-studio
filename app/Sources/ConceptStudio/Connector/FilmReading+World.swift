import Foundation

/// Cast & World.
extension FilmReading {
    struct Appearance: Encodable {
        let address: String
        let name: String
        let role: String
        let description: Words
        let pictures: Int
        let movementClip: Bool
        let voice: String?
    }

    struct Entry: Encodable {
        let address: String
        let kind: String
        let name: String
        let appearances: [Appearance]
    }

    private struct World: Encodable {
        let world: [Entry]
        let materials: [Appearance]
        let leftOut: [String]
    }

    func entries() -> [Entry] {
        project.entries.map(entry)
    }

    func appearance(_ asset: ProductionAsset) -> Appearance {
        Appearance(
            address: FilmAddress.worldItem(asset.id).address, name: asset.title, role: asset.role.displayName,
            description: Words(.part(.description(asset.id)), asset.description), pictures: asset.pictures.count,
            movementClip: asset.clip != nil, voice: asset.voiceCasting?.chosenVoice?.label
        )
    }

    private func entry(_ entry: WorldEntry) -> Entry {
        Entry(
            address: FilmAddress.worldItem(entry.id).address, kind: entry.kind.rawValue, name: entry.name,
            appearances: entry.appearances.map(appearance)
        )
    }

    func world() throws -> String {
        let entries = entries(), materials = project.materials.map(appearance)
        return try ReplyRoom.reply { room in
            let world = try room.keep(entries, address: \.address)
            let materials = try room.keep(materials, address: \.address)
            return World(world: world, materials: materials, leftOut: room.leftOut)
        }
    }

    /// An entry shares its first appearance's ID, so that address means the whole entry.
    func item(_ id: UUID) throws -> String {
        if let found = project.entries.first(where: { $0.id == id }) {
            return try AgentReply.json(entry(found))
        }
        guard let asset = project.assets.first(where: { $0.id == id }) else {
            throw StudioError.message("Cast & World has nothing at this address.")
        }
        return try AgentReply.json(appearance(asset))
    }
}
