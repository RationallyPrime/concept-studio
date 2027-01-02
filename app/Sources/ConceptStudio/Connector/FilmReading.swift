import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// What the read tool answers about a film. It reads through the facts the film buttons use and through the code the
/// screens use, so an agent is told what the director sees.
@MainActor struct FilmReading {
    let project: ProductionProject

    var facts: FilmFacts {
        FilmFacts(project: project)
    }

    /// Words that can be saved, with the version a change to them has to name.
    struct Words: Encodable {
        let address: String
        let text: String
        let version: String

        init(_ address: FilmAddress, _ text: String) {
            self.address = address.address
            self.text = text
            version = FilmPart.Text(text).version
        }
    }

    struct Fact: Encodable {
        let name: String
        let source: String
        let text: String?

        init(_ fact: ModelFact) {
            name = fact.name
            source = fact.source
            text = fact.text
        }
    }

    private struct Costs: Encodable {
        let currency: String
        let knownEstimate: Double?
        let perChosenTake: Double?
        let incomplete: Bool
    }

    private struct Film: Encodable {
        let film: String
        let name: String
        let selected: SelectionReport?
        let costs: Costs
        let world: [Entry]
        let materials: [Appearance]
        let scenes: [SceneOutline]
        let unreadableScenes: [String: String]
        let screenplay: Script?
        let scriptNote: String?
        let leftOut: [String]
    }

    /// The whole film: Cast & World, every scene with its shots' words, and the script.
    func film(id: String, selected: SelectionReport?) throws -> String {
        let spend = ProductionInspection.spend(project)
        let costs = Costs(
            currency: spend.currency, knownEstimate: spend.knownEstimate, perChosenTake: spend.perChosenTake,
            incomplete: spend.incomplete
        )
        let entries = entries(), materials = project.materials.map(appearance), scenes = project.scenes.map(outline)
        let broken = Dictionary(uniqueKeysWithValues: project.brokenScenes.map { ($0.id, $0.reason) })
        let found = Result { try project.screenplay() }
        return try ReplyRoom.reply { room in
            let world = try room.keep(entries, address: \.address)
            let materials = try room.keep(materials, address: \.address)
            let scenes = try room.keep(scenes, address: \.address)
            var screenplay: Script?
            var note: String?
            do {
                if let found = try found.get() {
                    screenplay = try script(found, into: &room)
                } else { note = "This film has no screenplay." }
            } catch { note = error.localizedDescription }
            return Film(
                film: id, name: project.name, selected: selected, costs: costs, world: world, materials: materials,
                scenes: scenes, unreadableScenes: broken, screenplay: screenplay, scriptNote: note,
                leftOut: room.leftOut
            )
        }
    }

    /// Anything smaller than the film, by its address.
    func part(_ address: FilmAddress) async throws -> String {
        switch address {
        case .script: return try wholeScript()
        case let .passage(id): return try await passage(id)
        case .world: return try world()
        case let .worldItem(id): return try item(id)
        case let .scene(scene): return try await self.scene(scene)
        case let .shot(scene, shot): return try oneShot(shot, in: scene)
        case let .take(scene, shot, take): return try AgentReply.json(oneTake(take, shot: shot, in: scene))
        case let .placement(scene, id):
            guard let placement = try await cut(scene).placements.first(where: { $0.first.id == id }) else {
                throw StudioError.message("This scene's cut has no placement with that ID.")
            }
            return try AgentReply.json(placement)
        case .costs: return try AgentReply.json(ProductionInspection.spend(project))
        case let .part(part): return try await saved(part)
        case .references, .blocking:
            throw StudioError.message("There are only pictures at \(address.address). Use look.")
        }
    }

    /// A part the film's Undo saves, as its own tool would change it.
    private func saved(_ part: FilmPart) async throws -> String {
        switch part {
        case .scriptLinks:
            return try AgentReply.json(links(requireScreenplay()))
        case let .cut(scene):
            return try await AgentReply.json(cut(scene))
        case .shotText, .description:
            let current = try project.read(part)
            return try AgentReply.json(Words(.part(part), current.text))
        case .blockout, .cast, .style, .entry:
            let current = try project.read(part)
            return try AgentReply.json(["address": part.address, "text": current.text, "version": current.version])
        }
    }
}
