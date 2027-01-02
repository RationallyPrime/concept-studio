import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// A film's words, read through the same readers the screens and the connector use.
extension SearchCorpus {
    /// Reads the shots side by side, because each take is a few small files and a long film has thousands.
    static func reading(_ film: ProductionProject) async -> Self {
        let shots = film.scenes.flatMap { scene in scene.shots.map { (scene: scene, shot: $0) } }
        var read = [Self](repeating: Self(), count: shots.count)
        await withTaskGroup(of: (Int, Self).self) { group in
            for (index, item) in shots.enumerated() {
                group.addTask {
                    var found = Self()
                    found.add(item.shot, in: item.scene, of: film)
                    return (index, found)
                }
            }
            for await (index, found) in group {
                read[index] = found
            }
        }
        var corpus = Self()
        for scene in film.scenes {
            corpus.add(SearchDocument(
                .scene(scene.id), in: .scenes, kind: "Scene", place: scene.name, fields: [(nil, scene.name)]
            ))
        }
        corpus.documents += read.flatMap(\.documents)
        corpus.unread = film.brokenScenes.count + read.reduce(0) { $0 + $1.unread }
        corpus.addScript(of: film)
        for asset in film.assets {
            corpus.add(SearchDocument(
                .world(asset.id), in: .world, kind: asset.kindLabel, place: asset.title,
                fields: [("Name", asset.title), (nil, asset.description)]
            ))
        }
        return corpus
    }

    /// The captions of one training set. `adapter` is nil for the set open in the window.
    mutating func add(captions: [ModelFact], set name: String, adapter: UUID?) {
        for caption in captions {
            add(SearchDocument(
                .caption(adapter: adapter, image: caption.name), in: .captions, kind: "Caption",
                place: "\(name) › \(caption.name)", fields: [(nil, caption.text)]
            ))
        }
    }

    private mutating func add(_ document: SearchDocument?) {
        if let document { documents.append(document) }
    }

    private mutating func attempt(_ body: (inout Self) throws -> Void) {
        do { try body(&self) } catch { unread += 1 }
    }

    private mutating func add(_ shot: Shot, in scene: PrevisScene, of film: ProductionProject) {
        let place = "\(scene.name) › \(shot.name)"
        attempt { corpus in
            let plan = try film.plan(sceneID: scene.id, shot: shot, scene: scene)
            corpus.add(SearchDocument(
                .shot(scene.id, shot.id), in: .shots, kind: "Shot", place: place,
                fields: [
                    ("Name", shot.name), ("Shot", plan.shotText(for: shot)),
                    ("Soundscape", plan.written("soundscape")), ("Music", plan.written("music")),
                ]
            ))
        }
        let names = Dictionary(scene.entities.map { ($0.id, $0.name) }) { first, _ in first }
        add(SearchDocument(
            .blockout(scene.id, shot.id), in: .shots, kind: "Blockout notes", place: place,
            fields: [
                ("Setting and action", shot.notes.description), ("Sound", shot.notes.sound),
                ("Music", shot.notes.music),
            ]
                + shot.notes.characters.map { (names[$0.entityID], $0.appearance) }
                + shot.dialogue.map { ($0.speakerID.flatMap { names[$0] } ?? "Line", $0.text) }
        ))
        attempt { try $0.addTakes(of: shot, in: scene, of: film, place: place) }
    }

    private mutating func addTakes(
        of shot: Shot, in scene: PrevisScene, of film: ProductionProject, place: String
    ) throws {
        let found = try film.readableTakes(sceneID: scene.id, shotID: shot.id)
        unread += found.unreadable
        // Numbered as the Takes step numbers them.
        for (index, take) in found.takes.enumerated() {
            var verdict: TakeVerdict?
            attempt { _ in verdict = try film.verdict(sceneID: scene.id, take: take) }
            add(SearchDocument(
                .take(scene.id, shot.id, take.id), in: .takes, kind: "Take", place: "\(place) › Take \(index + 1)",
                fields: [
                    ("Name", take.runName),
                    (verdict?.decision == .approved ? "Approved" : "Rejected", verdict?.reason),
                    ("Repair", take.repair?.change), ("Next repair", take.repair?.later),
                ]
            ))
        }
        attempt { corpus in
            // A blind note is about the pair, so it leads to the shot's takes and names neither.
            for review in try film.blindReviews(sceneID: scene.id, shotID: shot.id) {
                corpus.add(SearchDocument(
                    .take(scene.id, shot.id, nil), in: .takes, kind: "Blind A/B note", place: place,
                    fields: [(nil, review.verdict?.notes)]
                ))
            }
        }
    }

    private mutating func addScript(of film: ProductionProject) {
        attempt { corpus in
            guard let script = try film.screenplay()?.script else { return }
            for entry in script.title {
                corpus.add(SearchDocument(
                    .passage(nil), in: .script, kind: "Script", place: "Title page",
                    fields: [(entry.key, entry.lines.joined(separator: " "))]
                ))
            }
            for (index, passage) in script.passages.enumerated() {
                let heading = script.heading(of: index)?.text
                corpus.add(SearchDocument(
                    .passage(passage.id), in: .script, kind: passage.kind.label,
                    place: [heading, "line \(passage.line)"].compactMap(\.self).joined(separator: " · "),
                    fields: [(passage.speaker.flatMap { passage.kind == .character ? nil : $0 }, passage.text)]
                ))
            }
        }
    }
}

private extension ShotPlan {
    /// What someone wrote in one of Setup's fields beside the shot text.
    func written(_ input: String) -> String? {
        controls[H3CockpitFieldAddress(node: "35", input: input).fieldID]?.stringValue
    }
}
