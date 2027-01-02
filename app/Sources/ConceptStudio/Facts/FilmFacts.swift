import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// What in a film a fact is about.
struct FactPlace: Equatable {
    var scene: SceneID?
    var shot: ShotID?
    /// Nil for the shot's chosen take.
    var take: UUID?
    /// Frames of the take. Nil for evenly spaced ones.
    var frames: [Int]?
    /// One entry's appearance in Cast & World. Nil for everything the shot uses.
    var asset: UUID?
}

/// The facts a model may need about a film, one reader for each. Buttons and connected agents both read here, and
/// every reader goes through the code the screens use, so none of them can disagree with the window.
///
/// A fact the film doesn't have gives nothing: no script, a first shot, a take nobody rejected. Only a file that is
/// there and can't be read throws.
@MainActor struct FilmFacts {
    let project: ProductionProject
    /// The scene as an open window has it, when that is newer than the file.
    var openScene: PrevisScene?
    /// Shot settings an open window hasn't saved yet.
    var openPlans: [ShotID: ShotPlan] = [:]

    func read(_ kind: ModelFact.Kind, about place: FactPlace) async throws -> [ModelFact] {
        switch kind {
        case .references: try references(place)
        case .wardrobe: try wardrobe(place)
        case .script: try script(place)
        case .shotBefore: try neighbour(.shotBefore, of: place)
        case .shotAfter: try neighbour(.shotAfter, of: place)
        case .rejections: try rejections(place)
        case .takeFrames: try await takeFrames(place)
        case .worldPictures: try worldPictures(place)
        // It belongs to a whole cut. See `CutFacts`.
        case .cutSound: []
        // They belong to a training set, see `SetFacts`, or to the app, see `ManualSection`.
        case .captions, .manual: []
        }
    }

    // MARK: Words

    /// The passages linked to the shot, one fact for each scene heading they come under.
    func script(_ place: FactPlace) throws -> [ModelFact] {
        guard let (scene, shot) = find(place), let screenplay = try project.screenplay() else { return [] }
        let script = screenplay.script
        let passages = screenplay.passages(for: scene.id, shot: shot.id)
        return Dictionary(grouping: passages) { script.passages[$0].heading }
            .sorted { ($0.value.first ?? 0) < ($1.value.first ?? 0) }
            .map { _, indices in
                let heading = indices.first.flatMap { script.heading(of: $0)?.text }
                // A character's name on its own line is already in front of what they say.
                let said = indices.filter { script.passages[$0].kind != .character }
                let lines = (said.isEmpty ? indices : said).map { index in
                    let passage = script.passages[index]
                    guard let speaker = passage.speaker, passage.kind != .character else { return passage.text }
                    return "\(speaker): \(passage.text)"
                }
                let line = indices.first.map { script.passages[$0].line } ?? 1
                return ModelFact(
                    .script, name: ["Script", heading].compactMap(\.self).joined(separator: " · "),
                    source: "\(screenplay.name), from line \(line)", text: lines.joined(separator: "\n")
                )
            }
    }

    /// The shot right before or after this one in the scene: its words, and who wears what in it.
    func neighbour(_ side: ModelFact.Kind, of place: FactPlace) throws -> [ModelFact] {
        guard let (scene, shot) = find(place), let index = scene.shots.firstIndex(where: { $0.id == shot.id }) else {
            return []
        }
        let other = side == .shotBefore ? index - 1 : index + 1
        guard scene.shots.indices.contains(other) else { return [] }
        let next = scene.shots[other]
        let plan = try plan(next, in: scene)
        let words = plan.hasShotText(for: next) ? plan.shotText(for: next) : next.notes.description
        let text = ([words] + worn(plan.cast)).filter { !$0.isBlank }.joined(separator: "\n")
        guard !text.isEmpty else { return [] }
        return [ModelFact(
            side, name: next.name, source: side == .shotBefore ? "The shot before" : "The shot after", text: text
        )]
    }

    /// Who and what the shot uses, with the description that goes with each.
    func references(_ place: FactPlace) throws -> [ModelFact] {
        guard let (scene, shot) = find(place) else { return [] }
        let plan = try plan(shot, in: scene)
        // A shot can name a RefPack that isn't built yet. Cast & World still describes what it shows.
        let report = try? project.h3ReferenceUsage(scene: scene, shot: shot, plan: plan)
        return plan.routes.compactMap { route in
            guard let asset = asset(route.slug) else { return nil }
            let usages = report?.usages(forSlug: route.slug) ?? []
            let description = usages.map(\.group.description).first { !$0.isBlank } ?? asset.description
            guard !description.isBlank else { return nil }
            let labels = usages.flatMap(\.nativeLabels)
            let about = [
                asset.role.displayName, route.wornBy.flatMap(self.asset).map { "worn by \($0.name)" },
                labels.isEmpty ? nil : "called \(labels.joined(separator: ", ")) in the shot",
            ].compactMap(\.self).joined(separator: ", ")
            return ModelFact(.references, name: asset.title, source: "Cast & World: \(about)", text: description)
        }
    }

    /// Who wears what in the scene, or in what its shots use when nobody has chosen the scene's cast.
    func wardrobe(_ place: FactPlace) throws -> [ModelFact] {
        guard let scene = scene(place) else { return [] }
        let lines = worn(project.castToReuse(from: scene))
        guard !lines.isEmpty else { return [] }
        return [ModelFact(
            .wardrobe, name: "Wardrobe", source: "The cast of \(scene.name)", text: lines.joined(separator: "\n")
        )]
    }

    /// Why takes of the shot were turned down, the newest first. A verdict that was taken back doesn't count.
    func rejections(_ place: FactPlace) throws -> [ModelFact] {
        guard let (scene, shot) = find(place) else { return [] }
        return try project.readableTakes(sceneID: scene.id, shotID: shot.id).takes
            .filter { place.take == nil || $0.id == place.take }
            .compactMap { take in
                guard let verdict = try project.verdict(sceneID: scene.id, take: take),
                      verdict.decision == .rejected else { return nil }
                return (verdict, label(take))
            }
            .sorted { (first: (TakeVerdict, String), second: (TakeVerdict, String)) in
                first.0.date > second.0.date
            }
            .map { verdict, label in
                ModelFact(.rejections, name: label, source: "Why it was rejected", text: verdict.reason)
            }
    }

    // MARK: Pictures

    func takeFrames(_ place: FactPlace) async throws -> [ModelFact] {
        guard let (scene, shot) = find(place) else { return [] }
        let chosen = try project.edit(for: scene.id).chosenTakeByShot[shot.id].flatMap(UUID.init(uuidString:))
        guard let id = place.take ?? chosen else { return [] }
        let take = try project.take(sceneID: scene.id, shotID: shot.id, id: id)
        guard take.playableOutput != nil else { return [] }
        let stills = try await TakeStills.read(
            project, sceneID: scene.id, shotID: shot.id, takeID: id, frames: place.frames
        )
        return stills.stills.map { still in
            ModelFact(
                .takeFrames, name: "\(label(take)), frame \(still.frame)",
                source: "\(shot.name), \(stills.frameCount) frames counted from 0",
                content: .image(data: still.jpeg, mediaType: "image/jpeg")
            )
        }
    }

    /// The first picture of everything the shot uses, or every picture of one appearance.
    func worldPictures(_ place: FactPlace) throws -> [ModelFact] {
        try listWorldPictures(place).map(load)
    }

    /// A picture in Cast & World that has not been opened yet.
    struct WorldPicture {
        let asset: ProductionAsset
        let picture: ProductionPicture
    }

    /// The pictures `worldPictures` loads, so that someone who wants a few never opens the others.
    func listWorldPictures(_ place: FactPlace) throws -> [WorldPicture] {
        if let id = place.asset {
            guard let asset = project.assets.first(where: { $0.id == id }) else { return [] }
            return asset.pictures.map { WorldPicture(asset: asset, picture: $0) }
        }
        guard let (scene, shot) = find(place) else { return [] }
        return try plan(shot, in: scene).routes.compactMap { route in
            guard let asset = asset(route.slug), let first = asset.pictures.first else { return nil }
            return WorldPicture(asset: asset, picture: first)
        }
    }

    func load(_ found: WorldPicture) throws -> ModelFact {
        try ModelFact(
            .worldPictures, name: found.asset.title, source: "Cast & World: \(found.picture.name)",
            content: StudioAssistant.thumbnail(found.picture.source(in: project.directory))
        )
    }

    // MARK: Finding things

    private func scene(_ place: FactPlace) -> PrevisScene? {
        guard let id = place.scene else { return nil }
        return openScene?.id == id ? openScene : project.scenes.first { $0.id == id }
    }

    private func find(_ place: FactPlace) -> (scene: PrevisScene, shot: Shot)? {
        guard let scene = scene(place), let shot = scene.shots.first(where: { $0.id == place.shot }) else { return nil }
        return (scene, shot)
    }

    private func plan(_ shot: Shot, in scene: PrevisScene) throws -> ShotPlan {
        try openPlans[shot.id] ?? project.plan(sceneID: scene.id, shot: shot, scene: scene)
    }

    private func asset(_ slug: String) -> ProductionAsset? {
        project.assets.first { $0.slug == slug }
    }

    private func worn(_ cast: [SceneCastMember]) -> [String] {
        cast.compactMap { member in
            guard let person = member.wornBy.flatMap(asset), let outfit = asset(member.slug) else { return nil }
            let detail = outfit.description.isBlank ? "" : " (\(outfit.description))"
            return "\(person.name) wears \(outfit.title)\(detail)."
        }
    }

    private func label(_ take: TakeRecord) -> String {
        let name = take.runName.flatMap { $0.isBlank ? nil : $0 }
        return "Take \(name.map { "“\($0)”" } ?? String(take.id.uuidString.prefix(8)))"
    }
}

/// The facts a model may need about a training set. It has no film around it.
struct SetFacts {
    let project: StudioProject

    /// The saved caption of every picture and clip that has one, or of the ones named.
    func captions(of ids: Set<String>? = nil) -> [ModelFact] {
        project.images.compactMap { image in
            guard ids?.contains(image.id) ?? true, !image.caption.isBlank else { return nil }
            return ModelFact(
                .captions, name: image.id,
                source: image.isFinal ? "Final caption" : image.isImported ? "Imported caption" : "Caption",
                text: image.caption
            )
        }
    }
}
