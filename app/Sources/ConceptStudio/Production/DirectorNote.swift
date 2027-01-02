import AVFoundation
import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// One chosen performance at one position in the cut. A repeated shot can have different trims.
struct DirectorNote {
    struct Source {
        let title: String
        let take: TakeRecord
        let media: TakeMedia
        let url: URL
        let frames: Range<Int>

        var facts: String {
            let outfits = take.request.routes.compactMap { route in
                route.wornBy.map { "\($0) wears \(route.slug)" }
            }
            return [
                title, "Visible source frames \(frames.lowerBound)–\(frames.upperBound - 1)",
                outfits.joined(separator: ". "), take.request.reviewedPrompt,
            ].filter { !$0.isEmpty }.joined(separator: "\n")
        }

        func picture(at frame: Int) async throws -> UserContent {
            guard frames.contains(frame), media.presentationTimes.indices.contains(frame) else {
                throw StudioError.message("Choose a frame in this placement.")
            }
            let sample = try await MediaEditor.frame(url: url, at: media.time(ofSourceFrame: frame), pixels: 768)
            return try .image(data: MediaEditor.png(sample.image), mediaType: "image/png")
        }
    }

    let sceneID: SceneID
    let placementID: UUID
    let current: Source
    private let continuity: (source: Source, image: UserContent)?
    var previous: Source? {
        continuity?.source
    }

    let previousIssue: String?
    let pause: DirectorCutChange?
    let placement: SceneEdit.Placement
    /// The shot's text now. A new take starts from it, and replaces only this version of it.
    let shotText: FilmPart.Text
    /// What the next take renders with. The take in the cut can be from before a change of model.
    let shotModel: ShotRenderModel
    let fixedSeed: Int?
    let attempts: [TakeRecord]

    static func load(
        project: ProductionProject, scene: PrevisScene, edit: SceneEdit, cut: SceneCut,
        placementID: UUID, previousSceneID: SceneID
    ) async throws -> Self {
        guard let index = edit.placements.firstIndex(where: { $0.placementID == placementID }),
              try project.edit(for: scene.id) == edit else {
            throw StudioError.message("The cut changed. Select the placement again.")
        }
        let selected = edit.placements[index]
        guard let shot = scene.shots.first(where: { $0.id == selected.shotID }),
              let current = try source(selected, in: scene, edit: edit, project: project) else {
            throw StudioError.message("Choose a delivered take for this placement first.")
        }
        let continuity: (source: Source, image: UserContent)?
        let issue: String?
        do {
            let previous: Source?
            if previousSceneID == scene.id {
                previous = try edit.placements.prefix(index).last.flatMap {
                    try source($0, in: scene, edit: edit, project: project)
                }
            } else if let other = project.scenes.first(where: { $0.id == previousSceneID }) {
                let prior = try project.edit(for: other.id)
                previous = try prior.placements.last(where: { prior.chosenTakeByShot[$0.shotID] != nil }).flatMap {
                    try source($0, in: other, edit: prior, project: project)
                }
            } else { previous = nil }
            if let previous {
                continuity = try await (previous, previous.picture(at: previous.frames.upperBound - 1))
            } else { continuity = nil }
            issue = nil
        } catch {
            try Task.checkCancellation()
            continuity = nil
            issue = "The earlier movie is missing or unreadable. Restore it or select another scene to match clothes."
        }
        let pause = try await DirectorCutChange.prepare(
            .pause, for: placementID, in: project, scene: scene, edit: edit, cut: cut
        )
        return try Self(
            sceneID: scene.id, placementID: placementID, current: current, continuity: continuity,
            previousIssue: issue, pause: pause, placement: selected,
            shotText: project.read(.shotText(scene.id, selected.shotID)),
            shotModel: shot.model,
            fixedSeed: project.plan(sceneID: scene.id, shot: shot, scene: scene).fixedSeed,
            attempts: project.takes(sceneID: scene.id, shotID: selected.shotID)
        )
    }

    private static func source(
        _ placement: SceneEdit.Placement, in scene: PrevisScene, edit: SceneEdit, project: ProductionProject
    ) throws -> Source? {
        guard let id = edit.chosenTakeByShot[placement.shotID].flatMap(UUID.init(uuidString:)),
              let shot = scene.shots.first(where: { $0.id == placement.shotID }) else { return nil }
        let take = try project.take(sceneID: scene.id, shotID: shot.id, id: id)
        guard let output = take.completedMovie, let media = output.media else { return nil }
        let url = try project.reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: id)
        let start = placement.inFrame ?? 0, end = placement.outFrameExclusive ?? media.frameCount
        guard start >= 0, end > start, end <= media.frameCount, media.presentationTimes.count == media.frameCount,
              try RunArtifacts.sha256(of: url) == output.digest else {
            throw StudioError.message("Check the chosen movie and trim for \(shot.name).")
        }
        return Source(
            title: "\(scene.name) · \(shot.name) · \(take.runName ?? String(id.uuidString.prefix(8)))",
            take: take, media: media, url: url, frames: start ..< end
        )
    }

    /// A proposal belongs to the take, trim and file it was read from. Applying the pause only adds frames, so it
    /// leaves the repairs valid.
    @MainActor func requireCurrent(_ frames: Range<Int>, in project: ProductionProject) throws {
        let edit = try project.edit(for: sceneID)
        guard let place = edit.placements.first(where: { $0.placementID == placementID }),
              edit.chosenTakeByShot[place.shotID] == current.take.id.uuidString,
              (place.inFrame ?? 0) <= frames.lowerBound,
              (place.outFrameExclusive ?? current.media.frameCount) >= frames.upperBound,
              try project.take(sceneID: sceneID, shotID: place.shotID, id: current.take.id).completedMovie?.digest
              == current.take.completedMovie?.digest else {
            throw StudioError.message("The cut or its chosen take changed. Open the note again for this placement.")
        }
    }

    // MARK: Asking

    /// The facts about the film, with frames spread over what the shot plays, so a trim can name one.
    @MainActor func facts(from film: FilmFacts, for session: StudioSession) async throws -> ModelFacts {
        let shown = min(4, current.frames.count)
        let frames = (0 ..< shown).map { index in
            current.frames.lowerBound + (shown == 1 ? 0 : index * (current.frames.count - 1) / (shown - 1))
        }
        let place = FactPlace(scene: sceneID, shot: current.take.shotID, frames: frames)
        return try await session.gatherFacts(for: .directorNote) { try await film.read($0, about: place) }
    }

    /// Asks which way of doing each part of the note fits. Nothing in the film changes.
    @MainActor func propose(
        _ note: String, frames: Range<Int>, knowing facts: ModelFacts, using session: StudioSession,
        film: ProductionProject, transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> Proposal {
        guard !frames.isEmpty, current.frames.contains(frames.lowerBound),
              frames.upperBound <= current.frames.upperBound
        else { throw StudioError.message("Choose frames inside the visible shot.") }
        var content: [UserContent] = try await [
            .text("Chosen take\n\(current.facts)\nMarked source frames \(frames.lowerBound)–\(frames.upperBound - 1)"),
            current.picture(at: frames.lowerBound),
        ]
        if let continuity {
            content.append(.text("Earlier scene\n\(continuity.source.facts)"))
            content.append(continuity.image)
        }
        content.append(.text(edit))
        content.append(.text("The shot’s text\n\(shotText.text)"))
        content.append(.text("Director’s note\n\(note)"))
        try Task.checkCancellation()
        return try await session.ask(
            .directorNote, about: content, knowing: facts, for: form(for: note, knowing: facts).answer, film: film,
            transport: transport
        ).output
    }

    @MainActor private var edit: String {
        var lines = [
            "The edit",
            "The take has source frames 0–\(current.media.frameCount - 1). "
                + "The shot plays \(current.frames.lowerBound)–\(current.frames.upperBound - 1).",
        ]
        if let crop = placement.crop {
            let edges = [crop.x, crop.y, crop.x + crop.width, crop.y + crop.height].map { Int(($0 * 1000).rounded()) }
            lines.append("It already shows only the part \(edges) of the picture.")
        }
        lines.append("Spare frames for a pause: "
            + (pause?.changes.joined(separator: "; ") ?? "none, but the director can still ask for one") + ".")
        let refused = TakeRepair.Operation.allCases.compactMap { operation in
            refusal(operation).map { "\(operation.rawValue): \($0)" }
        }
        if !refused.isEmpty { lines += ["What this take can’t have"] + refused }
        return lines.joined(separator: "\n")
    }

    /// Why no marks on this take would allow the repair. Nil when some do.
    @MainActor private func refusal(_ operation: TakeRepair.Operation) -> String? {
        TakeRepair.issue(operation, of: current.take, frames: 0 ..< 1)
    }

    @MainActor private func form(for note: String, knowing facts: ModelFacts) -> Form {
        let own = ([shotText.text] + facts.sent.filter { $0.kind == .references }.map(\.source))
            .joined(separator: "\n")
        return Form(
            note: note, routes: Route.allCases.filter { $0.repair.map { refusal($0) == nil } ?? true },
            frameCount: current.media.frameCount, plays: current.frames, crop: placement.crop,
            model: shotModel,
            labels: Set(ShotPromptCompiler.nativeTags(in: own) + ShotPromptCompiler.aliasTags(in: own))
        )
    }
}
