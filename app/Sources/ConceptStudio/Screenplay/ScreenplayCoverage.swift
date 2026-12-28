import Foundation
import PrevisCore
import ShotsMedia

/// What the saved cut has for the scenes and shots a script is linked to.
struct ScreenplayCoverage {
    enum State: String, Encodable {
        /// At least one placement in the cut plays the shot's chosen take.
        case inCut = "in_cut"
        /// The shot has a place in the cut and no movie to play there.
        case noMovie = "no_movie"
        case notInCut = "not_in_cut"
        /// Only the scene is linked, so nothing says which shot covers the words.
        case sceneOnly = "scene_only"
        /// The scene or the shot is gone, or can't be read.
        case missing
    }

    struct Scene {
        /// Its place in the film's story order, counted from one.
        let number: Int
        let scene: PrevisScene
        let edit: SceneEdit
        let revision: String
        let cut: SceneCut
        /// The chosen take's place among the shot's takes, as Studio numbers them.
        let takeNumbers: [ShotID: Int]
    }

    struct Row {
        let target: ScreenplayLinks.Target
        let state: State
        var scene: Scene?
        var shot: Shot?
        var takeID: String?
        var placements: [ProductionInspection.Placement] = []
        var problem: String?
    }

    private(set) var scenes: [SceneID: Scene] = [:]
    private var problems: [SceneID: String] = [:]
    /// The scenes this was asked for. Nothing is known about any other.
    private var read: Set<SceneID> = []

    init() {}

    /// Reads only the scenes asked for. One that can't be read is reported, not thrown.
    init(_ project: ProductionProject, scenes ids: Set<SceneID>) async throws {
        read = ids
        for (index, scene) in project.scenes.enumerated() where ids.contains(scene.id) {
            do {
                let edit = try project.edit(for: scene.id)
                var numbers: [ShotID: Int] = [:]
                for (shot, take) in edit.chosenTakeByShot {
                    let takes = try project.readableTakes(sceneID: scene.id, shotID: shot).takes
                    numbers[shot] = takes.firstIndex { $0.id.uuidString == take }.map { $0 + 1 }
                }
                scenes[scene.id] = try await Scene(
                    number: index + 1, scene: scene, edit: edit, revision: edit.revision(),
                    cut: project.resolveCut(scene: scene, edit: edit), takeNumbers: numbers
                )
            } catch {
                try Task.checkCancellation()
                problems[scene.id] = error.localizedDescription
            }
        }
        for broken in project.brokenScenes where ids.contains(broken.id) {
            problems[broken.id] = broken.reason
        }
    }

    /// Nil until the target's scene has been read.
    func row(for target: ScreenplayLinks.Target) -> Row? {
        guard read.contains(target.sceneID) else { return nil }
        guard let scene = scenes[target.sceneID] else {
            let reason = problems[target.sceneID] ?? "This scene is no longer in the film."
            return Row(target: target, state: .missing, problem: reason)
        }
        guard let id = target.shotID else { return Row(target: target, state: .sceneOnly, scene: scene) }
        guard let shot = scene.scene.shots.first(where: { $0.id == id }) else {
            return Row(
                target: target, state: .missing, scene: scene, problem: "This shot is no longer in the scene."
            )
        }
        let placements = ProductionInspection.placements(edit: scene.edit, cut: scene.cut).filter { $0.shotID == id }
        let plays = scene.placements(of: [id]).contains { $0.url != nil }
        return Row(
            target: target, state: plays ? .inCut : placements.isEmpty ? .notInCut : .noMovie, scene: scene,
            shot: shot, takeID: scene.edit.chosenTakeByShot[id], placements: placements
        )
    }

    /// The best any of a passage's links can say. Nil when nothing is linked, or nothing has been read yet.
    func state(for targets: [ScreenplayLinks.Target]) -> State? {
        let found = targets.compactMap { row(for: $0)?.state }
        return [.inCut, .noMovie, .notInCut, .sceneOnly, .missing].first(where: found.contains)
    }
}

extension ScreenplayCoverage.Row {
    /// Where the cut first shows a movie of this shot. An earlier placement can be without one.
    var firstPlayingFrame: Int? {
        guard let shot, let scene else { return nil }
        return scene.placements(of: [shot.id]).filter { $0.url != nil }
            .map { EditorialReviewRevision.timelineRange(of: $0).lowerBound }.min()
    }
}

extension ScreenplayCoverage.Scene {
    /// Every placement of these shots, in the order the cut plays them.
    func placements(of shots: Set<ShotID>) -> [SceneCut.Placement] {
        zip(edit.placements, cut.placements).filter { shots.contains($0.0.shotID) }.map(\.1)
    }

    /// Changes with anything that changes what `section` plays: a trim, another take or a new finish.
    func content(of shots: Set<ShotID>) -> [String] {
        [revision] + placements(of: shots).map { "\($0.id) \($0.url?.path ?? "")" }
    }

    /// Those placements alone, one after another, as trimmed and finished in the scene. Nil when none has a movie.
    func section(of shots: Set<ShotID>) -> SceneCut? {
        let playing = placements(of: shots).filter { $0.url != nil }
        guard !playing.isEmpty else { return nil }
        return SceneCut(
            name: cut.name, size: cut.size, frameDuration: cut.frameDuration,
            editFrameDuration: TakeReviewTiming.shotTime(1), placements: playing
        )
    }
}
