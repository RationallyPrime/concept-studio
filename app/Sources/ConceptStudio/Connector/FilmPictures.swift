import ConceptCore
import Foundation
import MCP
import PrevisCore
import ShotsMedia

/// What the look tool shows of a film: frames from a take, the blocking of a shot and pictures from Cast & World.
@MainActor struct FilmPictures {
    let project: ProductionProject

    private var facts: FilmFacts {
        FilmFacts(project: project)
    }

    func content(_ address: FilmAddress, show: [Int]?) async throws -> [ContentBlock] {
        switch address {
        case let .take(scene, shot, take):
            return try await frames(take, shot: shot, in: scene, show: show)
        case let .shot(scene, shot):
            let chosen = try project.edit(for: scene).chosenTakeByShot[shot].flatMap(UUID.init(uuidString:))
            guard let chosen else {
                throw StudioError.message("This shot has no chosen take. Look at one of its takes or its blocking.")
            }
            return try await frames(chosen, shot: shot, in: scene, show: show)
        case let .blocking(scene, shot):
            return try await blocking(shot, in: scene, show: show)
        case let .references(scene, shot):
            return try pictures(facts.listWorldPictures(FactPlace(scene: scene, shot: shot)), show: show)
        case let .worldItem(id):
            return try pictures(worldPictures(of: id), show: show)
        default:
            throw StudioError.message(
                "There are no pictures at \(address.address). Look at a take, a shot, its blocking or references, "
                    + "or something in Cast & World."
            )
        }
    }

    private func frames(_ take: UUID, shot: ShotID, in scene: SceneID, show: [Int]?) async throws -> [ContentBlock] {
        try project.requireTake(take, shot: shot, in: scene)
        let found = try await facts.takeFrames(FactPlace(scene: scene, shot: shot, take: take, frames: show))
        guard !found.isEmpty else { throw StudioError.message("This take has no delivered movie to look at.") }
        return Self.blocks(found)
    }

    /// Drawn as the Staging step draws it, over the location picture when the shot has one.
    private func blocking(_ id: ShotID, in sceneID: SceneID, show: [Int]?) async throws -> [ContentBlock] {
        let scene = try project.editableScene(sceneID)
        guard let shot = scene.shots.first(where: { $0.id == id }) else {
            throw StudioError.message("There is no shot with the ID “\(id)” in this scene.")
        }
        guard shot.hasBlocking(in: scene) else { throw StudioError.message("This shot has no blocking.") }
        let numbers = try TakeStills.choose(show, of: shot.frameCount)
        guard ShotFrameRenderer.isAvailable,
              let drawer = try StoryboardFrames.Drawer(
                  scene, shot: shot, catalog: .bundled(),
                  plates: PlateImages(folder: PlateImages.folder(inProject: project.directory)),
                  renderer: ShotFrameRenderer()
              ) else { throw StudioError.message("This shot’s blocking can’t be drawn on this Mac.") }
        var content: [ContentBlock] = [
            .text("\(shot.name) has \(shot.frameCount) frames of blocking, numbered from 0."),
        ]
        for number in numbers {
            guard let image = await drawer.image(number) else { continue }
            content.append(.text("Frame \(number)"))
            try content.append(.image(TakeStills.jpeg(image), mimeType: "image/jpeg"))
        }
        return content
    }

    /// Every picture of the entry or appearance at this address.
    private func worldPictures(of id: UUID) throws -> [FilmFacts.WorldPicture] {
        let appearances = project.entries.first { $0.id == id }?.appearances.map(\.id) ?? [id]
        guard project.assets.contains(where: { appearances.contains($0.id) }) else {
            throw StudioError.message("Cast & World has nothing at this address.")
        }
        return try appearances.flatMap { try facts.listWorldPictures(FactPlace(asset: $0)) }
    }

    private func pictures(_ found: [FilmFacts.WorldPicture], show: [Int]?) throws -> [ContentBlock] {
        guard !found.isEmpty else { throw StudioError.message("There are no pictures here yet.") }
        let numbers = show ?? Array(found.indices.prefix(TakeStills.limit))
        guard numbers.count <= TakeStills.limit, numbers.allSatisfy(found.indices.contains) else {
            throw StudioError.message(
                "Ask for at most \(TakeStills.limit) of the pictures 0 to \(found.count - 1) at a time."
            )
        }
        let shown = numbers.map(String.init).joined(separator: ", ")
        let count = "\(found.count) pictures, numbered from 0. Showing \(shown)."
        return try [.text(count)] + Self.blocks(numbers.map { try facts.load(found[$0]) })
    }

    /// Each picture under its name and where it came from.
    static func blocks(_ facts: [ModelFact]) -> [ContentBlock] {
        facts.flatMap { fact -> [ContentBlock] in
            guard case let .image(data, type) = fact.content else { return [] }
            return [.text("\(fact.name). \(fact.source)."), .image(data, mimeType: type)]
        }
    }
}
