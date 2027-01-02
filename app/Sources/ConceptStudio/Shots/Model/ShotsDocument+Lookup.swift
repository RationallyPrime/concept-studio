import PrevisCore

/// Where an item is in the document. A command that names something gone fails with what is missing.
extension ShotsDocument {
    func sceneIndex(_ id: SceneID) throws -> Int {
        guard let index = scenes.firstIndex(where: { $0.id == id }) else { throw ShotsEditingError.missing("scene") }
        return index
    }

    func shotIndex(_ id: ShotID) throws -> (scene: Int, shot: Int) {
        try place(of: id, in: \.shots, named: "shot")
    }

    func entityIndex(_ id: EntityID) throws -> (scene: Int, entity: Int) {
        try place(of: id, in: \.entities, named: "entity")
    }

    private func place<Item: Identifiable>(
        of id: Item.ID, in items: KeyPath<PrevisScene, [Item]>, named name: String
    ) throws -> (Int, Int) {
        for scene in scenes.indices {
            if let item = scenes[scene][keyPath: items].firstIndex(where: { $0.id == id }) { return (scene, item) }
        }
        throw ShotsEditingError.missing(name)
    }
}
