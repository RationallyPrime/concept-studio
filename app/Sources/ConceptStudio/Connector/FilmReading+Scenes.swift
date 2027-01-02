import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// Scenes, shots, takes and the cut.
extension FilmReading {
    struct ShotOutline: Encodable {
        let address: String
        let name: String
        let text: Words?
        let seconds: Double
        let uses: [String]
        let chosenTake: String?
        let takes: Int
        let problem: String?
    }

    struct SceneOutline: Encodable {
        let address: String
        let name: String
        let cutVersion: String?
        let shots: [ShotOutline]
        let problem: String?
    }

    struct CutAddresses: Encodable {
        let address: String
        let shot: String
        let take: String?
    }

    struct Cut: Encodable {
        let address: String
        let version: String
        let frameRate: Int
        let durationFrames: Int
        let loudness: String
        let placements: [Merged<ProductionInspection.Placement, CutAddresses>]
    }

    struct TakeDetails: Encodable {
        let address: String
        let name: String?
        let chosen: Bool
        let queued: Date
        /// Absent until a movie has arrived.
        let frames: Int?
        let failure: String?
        let warning: String?
        let sentPrompt: String?
    }

    struct Take: Encodable {
        let record: ProductionInspection.Attempt
        let details: TakeDetails

        func encode(to encoder: any Encoder) throws {
            try Merged(first: record, second: details).encode(to: encoder)
        }
    }

    struct CastMember: Encodable {
        let address: String
        let name: String
        let wornBy: String?
    }

    struct Line: Encodable {
        let startFrame: Int
        let text: String
    }

    struct ShotDetail: Encodable {
        let address: String
        let name: String
        var text: Words?
        var model: String
        var seconds: Double
        var size: String
        var promptFields: [String] = []
        var notes: String
        var dialogue: [Line] = []
        var hasBlocking: Bool
        var passages: [String] = []
        var script: [Fact] = []
        var references: [Fact] = []
        var chosenTake: String?
        var takes: [Take] = []
        var unreadableTakes = 0
        var problems: [String] = []
        /// Only when one shot is read. A scene has them all side by side.
        var shotBefore: [Fact]?
        var shotAfter: [Fact]?
        var wardrobe: [Fact]?
        var leftOut: [String]?
    }

    struct SceneDetail: Encodable {
        let address: String
        let name: String
        let style: String
        let wardrobe: [Fact]
        let cast: [CastMember]
        let cut: Cut
        let shots: [ShotDetail]
        let leftOut: [String]
    }

    func outline(_ scene: PrevisScene) -> SceneOutline {
        var problem: String?
        var edit: SceneEdit?
        do { edit = try project.edit(for: scene.id) } catch { problem = error.localizedDescription }
        let shots = scene.shots.map { shot in
            var text: Words?
            var uses: [String] = []
            var takes = 0
            var trouble: String?
            do {
                let plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
                text = Words(.part(.shotText(scene.id, shot.id)), plan.shotText(for: shot))
                uses = plan.routes.compactMap { asset($0.slug)?.title }
                takes = try project.takeIDs(sceneID: scene.id, shotID: shot.id).count
            } catch { trouble = error.localizedDescription }
            return ShotOutline(
                address: FilmAddress.shot(scene.id, shot.id).address, name: shot.name, text: text,
                seconds: shot.duration, uses: uses, chosenTake: chosenTake(edit, scene: scene.id, shot: shot.id),
                takes: takes, problem: trouble
            )
        }
        return SceneOutline(
            address: FilmAddress.scene(scene.id).address, name: scene.name, cutVersion: try? edit?.revision(),
            shots: shots, problem: problem
        )
    }

    func scene(_ id: SceneID) async throws -> String {
        let scene = try project.editableScene(id)
        let cut = try await cut(id)
        let edit = try project.edit(for: id)
        let shots = scene.shots.map { detail($0, in: scene, edit: edit) }
        let wardrobe = (try? facts.wardrobe(FactPlace(scene: id)).map(Fact.init)) ?? []
        let cast = project.castToReuse(from: scene).compactMap { member in
            asset(member.slug).map { found in
                CastMember(
                    address: FilmAddress.worldItem(found.id).address, name: found.title,
                    wornBy: member.wornBy.flatMap(asset)?.title
                )
            }
        }
        return try ReplyRoom.reply { room in
            let shots = try room.keep(shots, address: \.address)
            return SceneDetail(
                address: FilmAddress.scene(id).address, name: scene.name, style: project.style(for: id).rawValue,
                wardrobe: wardrobe, cast: cast, cut: cut, shots: shots, leftOut: room.leftOut
            )
        }
    }

    func oneShot(_ id: ShotID, in sceneID: SceneID) throws -> String {
        let scene = try project.editableScene(sceneID)
        guard let shot = scene.shots.first(where: { $0.id == id }) else {
            throw StudioError.message("There is no shot with the ID “\(id)” in this scene.")
        }
        var result = try detail(shot, in: scene, edit: project.edit(for: sceneID))
        let place = FactPlace(scene: sceneID, shot: id)
        do {
            result.shotBefore = try facts.neighbour(.shotBefore, of: place).map(Fact.init)
            result.shotAfter = try facts.neighbour(.shotAfter, of: place).map(Fact.init)
            result.wardrobe = try facts.wardrobe(place).map(Fact.init)
        } catch { result.problems.append(error.localizedDescription) }
        // The newest takes matter most, so they are the ones kept.
        let newest = Array(result.takes.reversed())
        return try ReplyRoom.reply { room in
            result.takes = try room.keep(newest, address: \.details.address).reversed()
            result.leftOut = room.leftOut
            return result
        }
    }

    /// One unreadable file leaves a note instead of losing the rest of the scene.
    private func detail(_ shot: Shot, in scene: PrevisScene, edit: SceneEdit) -> ShotDetail {
        let place = FactPlace(scene: scene.id, shot: shot.id)
        var result = ShotDetail(
            address: FilmAddress.shot(scene.id, shot.id).address, name: shot.name, model: shot.model.title,
            seconds: shot.duration, size: "\(shot.canvas.width) × \(shot.canvas.height)",
            notes: shot.notes.description,
            dialogue: shot.dialogue.map { Line(startFrame: $0.startFrame, text: $0.text) },
            hasBlocking: shot.hasBlocking(in: scene),
            chosenTake: chosenTake(edit, scene: scene.id, shot: shot.id)
        )
        func attempt(_ body: () throws -> Void) {
            do { try body() } catch { result.problems.append(error.localizedDescription) }
        }
        attempt {
            let plan = try project.plan(sceneID: scene.id, shot: shot, scene: scene)
            result.text = Words(.part(.shotText(scene.id, shot.id)), plan.shotText(for: shot))
            result.promptFields = plan.sharedPromptFields
        }
        attempt { result.references = try facts.references(place).map(Fact.init) }
        attempt {
            result.script = try facts.script(place).map(Fact.init)
            guard let screenplay = try project.screenplay() else { return }
            result.passages = screenplay.passages(for: scene.id, shot: shot.id)
                .map { FilmAddress.passage(screenplay.script.passages[$0].id).address }
        }
        attempt {
            let found = try project.readableTakes(sceneID: scene.id, shotID: shot.id)
            result.unreadableTakes = found.unreadable
            result.takes = try found.takes.map {
                try take($0, shot: shot.id, in: scene.id, edit: edit, sentPrompt: false)
            }
        }
        return result
    }

    func oneTake(_ id: UUID, shot: ShotID, in scene: SceneID) throws -> Take {
        try project.requireTake(id, shot: shot, in: scene)
        return try take(
            project.take(sceneID: scene, shotID: shot, id: id), shot: shot, in: scene,
            edit: project.edit(for: scene), sentPrompt: true
        )
    }

    private func take(
        _ take: TakeRecord, shot: ShotID, in scene: SceneID, edit: SceneEdit, sentPrompt: Bool
    ) throws -> Take {
        try Take(
            record: ProductionInspection.attempt(take, scene: scene, in: project),
            details: TakeDetails(
                address: FilmAddress.take(scene, shot, take.id).address,
                name: take.runName.flatMap { $0.isEmpty ? nil : $0 },
                chosen: edit.chosenTakeByShot[shot] == take.id.uuidString, queued: take.execution.queuedAt,
                frames: take.playableOutput?.media?.frameCount, failure: take.execution.failure.map(withoutPaths),
                warning: take.execution.warning.map(withoutPaths),
                sentPrompt: sentPrompt ? take.submittedPrompt : nil
            )
        )
    }

    /// Where the film and the user's files are on this Mac stays on this Mac.
    private func withoutPaths(_ text: String) -> String {
        // The film's folder first, because its name can have spaces in it. Any other path keeps only its last part.
        [project.directory.resolvingSymlinksInPath().path, project.directory.path]
            .reduce(text) { $0.replacingOccurrences(of: $1, with: "the film’s folder") }
            .replacingOccurrences(of: #"(?<![\w/:.])/(?:[^/\s"']+/)+"#, with: "", options: .regularExpression)
    }

    func cut(_ scene: SceneID) async throws -> Cut {
        try await cut(scene, showing: project.edit(for: scene))
    }

    /// `edit` can be one that isn't saved, for a preview. `version` is then still the saved cut's.
    func cut(_ id: SceneID, showing edit: SceneEdit, version: String? = nil) async throws -> Cut {
        let scene = try project.editableScene(id)
        let resolved = try await project.resolveCut(scene: scene, edit: edit)
        let placements = ProductionInspection.placements(edit: edit, cut: resolved).map { placement in
            Merged(first: placement, second: CutAddresses(
                address: FilmAddress.placement(id, placement.id).address,
                shot: FilmAddress.shot(id, placement.shotID).address,
                take: placement.takeID.flatMap(UUID.init(uuidString:))
                    .map { FilmAddress.take(id, placement.shotID, $0).address }
            ))
        }
        return try Cut(
            address: FilmPart.cut(id).address, version: version ?? edit.revision(), frameRate: FrameGrid.fps,
            durationFrames: Int((resolved.duration.seconds * Double(FrameGrid.fps)).rounded()),
            loudness: (edit.loudness ?? .noChange).rawValue, placements: placements
        )
    }

    private func chosenTake(_ edit: SceneEdit?, scene: SceneID, shot: ShotID) -> String? {
        edit?.chosenTakeByShot[shot].flatMap(UUID.init(uuidString:))
            .map { FilmAddress.take(scene, shot, $0).address }
    }

    func asset(_ slug: String) -> ProductionAsset? {
        project.assets.first { $0.slug == slug }
    }
}
