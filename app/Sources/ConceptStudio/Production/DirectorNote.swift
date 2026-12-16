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
            let sample = try await MediaEditor.frame(url: url, seconds: media.presentationTimes[frame], pixels: 768)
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
    let pause: DirectorPause?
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
        guard let current = try source(selected, in: scene, edit: edit, project: project) else {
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
            issue = "The earlier movie is missing or unreadable. Restore it or select another scene to match a coat."
        }
        let pause = try await DirectorPause.prepare(project: project, scene: scene, edit: edit, cut: cut, index: index)
        return try Self(
            sceneID: scene.id, placementID: placementID, current: current, continuity: continuity,
            previousIssue: issue, pause: pause,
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

    func propose(_ note: String, frames: Range<Int>, using endpoint: ResolvedEndpoint) async throws -> Proposal {
        guard !frames.isEmpty, current.frames.contains(frames.lowerBound),
              frames.upperBound <= current.frames.upperBound
        else { throw StudioError.message("Choose frames inside the visible shot.") }
        let stage = StructuredStage<Proposal>(
            name: "Director’s note", endpoint: endpoint, schemaName: "DirectorNote", schema: Proposal.schema, retries: 0
        )
        var content: [UserContent] = try await [
            .text("Chosen take\n\(current.facts)\nMarked source frames \(frames.lowerBound)–\(frames.upperBound - 1)"),
            current.picture(at: frames.lowerBound),
        ]
        if let continuity {
            content.append(.text("Continuity reference\n\(continuity.source.facts)"))
            content.append(continuity.image)
        }
        let timing = pause?.changes.joined(separator: "\n") ?? "No spare half-second in the edit."
        content.append(.text("Available timeline edit\n\(timing)\nDirector’s note\n\(note)"))
        try Task.checkCancellation()
        let result = try await stage.run(instructions: """
        The first image is the marked frame of the chosen take. The optional second image shows earlier wardrobe.
        Propose only changes the director requests. Return at most one action per kind. You cannot edit anything, \
        quote a price or start a render.
        List every other change the director asks for in unsupported, briefly and in their words. Never turn it \
        into a different action. A question is not a change.
        In keep, list only what the director explicitly asks to leave alone: picture for faces, clothes, place and \
        light outside the change, performance for acting and movement, sound for voices, music and effects, length \
        for duration. Never decide whether it can be kept. The app checks that.
        hand and coat are separate, rectangular repairs. For each write a self-contained visual instruction for \
        that change alone, preserving performance, camera and lighting. For the coat use the actual garment \
        visible in the continuity reference. Do not invent a missing reference.
        Locate each affected area in the FIRST image as [left, top, right, bottom] in 0–1000 coordinates from \
        the upper left. If uncertain, return an empty box so the director can draw it.
        Use pause for a half-second hesitation before the answer, even if no spare frames are available. \
        Its box is empty. Timing and spending are decided by the app.
        """, messages: [.user(content)]) { reply in
            let kinds = reply.actions.map(\.kind)
            guard Set(kinds).count == kinds.count,
                  (reply.actions.map(\.change) + reply.unsupported).allSatisfy({
                      !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                  })
            else {
                return ["Supply one clear proposal per requested change."]
            }
            return []
        }
        return result.output
    }

    enum Kind: String, Decodable, CaseIterable {
        case hand, coat, pause
    }

    struct Action: Decodable, Identifiable {
        let kind: Kind
        let change: String
        let box: [Int]
        let id = UUID()

        func region(in media: TakeMedia) -> RepairRegion? {
            guard kind != .pause, box.count == 4, box.allSatisfy({ (0 ... 1000).contains($0) }),
                  box[0] < box[2], box[1] < box[3], media.width > 0, media.height > 0 else { return nil }
            // Normalize each axis separately, then use the same source-pixel rounding as drawing a mask.
            let size = CGSize(width: media.width, height: media.height)
            func point(_ i: Int) -> CGPoint {
                CGPoint(x: CGFloat(box[i]) * size.width / 1000, y: CGFloat(box[i + 1]) * size.height / 1000)
            }
            return .selection(from: point(0), to: point(2), in: size, width: media.width, height: media.height)
        }
    }

    struct Proposal: Decodable {
        var actions: [Action] = []
        /// What the director asked to leave alone.
        var keep: Set<RevisionScope.Part> = []
        /// Requests no action here can carry out.
        var unsupported: [String] = []

        static let schema: JSONValue = .object([
            "type": .string("object"),
            "properties": .object([
                "actions": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("object"),
                        "properties": .object([
                            "kind": .object([
                                "type": .string("string"),
                                "enum": .array(Kind.allCases.map { .string($0.rawValue) }),
                            ]),
                            "change": .object(["type": .string("string")]),
                            "box": .object(["type": .string("array"), "items": .object(["type": .string("integer")])]),
                        ]),
                        "required": .array([.string("kind"), .string("change"), .string("box")]),
                        "additionalProperties": .bool(false),
                    ]),
                ]),
                "keep": .object([
                    "type": .string("array"),
                    "items": .object([
                        "type": .string("string"),
                        "enum": .array(RevisionScope.Part.allCases.map { .string($0.rawValue) }),
                    ]),
                ]),
                "unsupported": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
            ]),
            "required": .array([.string("actions"), .string("keep"), .string("unsupported")]),
            "additionalProperties": .bool(false),
        ])
    }
}

extension DirectorNote.Action {
    /// Identity belongs to this specific proposal, even if a revised note requests the same kind.
    private enum CodingKeys: CodingKey { case kind, change, box }
}
