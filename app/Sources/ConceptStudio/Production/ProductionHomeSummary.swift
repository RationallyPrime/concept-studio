import Foundation
import PrevisCore

struct ProductionHomeSummary {
    struct Result {
        let scene: PrevisScene
        let shot: Shot
        let url: URL
        let date: Date
        let label: String
        let caption: String
    }

    struct Row {
        let facts: SceneRowSummary
        let movies: [ShotID: URL]
    }

    enum Action {
        case plan(SceneID, ShotID)
        case cast(UUID?)
        case review(PrevisScene, Shot, [TakeRecord], UUID)
    }

    struct Waiting {
        let area: String
        let title: String
        let reason: String
        let link: String
        var primary: String?
        let action: Action
    }

    var newest: Result?
    var scenes: [SceneID: Row] = [:]
    var waiting: [Waiting] = []
    /// Takes whose file could not be read; they are left out of every count here.
    var unreadableTakes = 0

    @MainActor static func load(_ project: ProductionProject, defaults: UserDefaults) async throws -> Self {
        var summary = Self()
        var review: (Date, Waiting)?
        var plan: Waiting?
        for scene in project.scenes {
            try Task.checkCancellation()
            let edit = try project.edit(for: scene.id)
            var movies: [ShotID: URL] = [:]
            var media: [ShotID: TakeMedia] = [:]
            for shot in scene.shots {
                let readable = try project.readableTakes(sceneID: scene.id, shotID: shot.id)
                let takes = readable.takes
                summary.unreadableTakes += readable.unreadable
                let chosen = edit.chosenTakeByShot[shot.id]
                let matched = shotTakes(project, scene: scene, shot: shot, takes: takes, chosen: chosen)
                if let candidate = matched.result, candidate.date >= summary.newest?.date ?? .distantPast {
                    summary.newest = candidate
                }
                movies[shot.id] = matched.chosen
                media[shot.id] = takes.first { $0.id.uuidString == chosen }?.playableOutput?.media
                let fresh = ShotTakeVisits.newTakes(
                    in: takes,
                    projectID: project.id,
                    sceneID: scene.id,
                    shotID: shot.id,
                    chosen: chosen,
                    defaults: defaults
                )
                if let latest = fresh.max(by: { ($0.playableOutput?.downloadedAt ?? .distantPast)
                           < ($1.playableOutput?.downloadedAt ?? .distantPast)
                   }), let date = latest.playableOutput?.downloadedAt,
                   date >= review?.0 ?? .distantPast {
                    let count = fresh.count
                    let noun = count == 1 ? "take" : "takes"
                    let chosenNumber = takes.firstIndex { $0.id.uuidString == chosen }
                    let choice = chosenNumber.map { "Take \($0 + 1) is still the chosen one." }
                        ?? "Choose one for the scene."
                    let age = date.formatted(.relative(presentation: .named))
                    review = (date, Waiting(
                        area: scene.name,
                        title: "Choose a take for “\(shot.name)”",
                        reason: "\(count) new \(noun) finished \(age). \(choice)",
                        link: "Review takes",
                        primary: "Review \(count) new \(noun)",
                        action: .review(scene, shot, takes, latest.id)
                    ))
                }
                if plan == nil, let shotPlan = try? project.plan(sceneID: scene.id, shot: shot, scene: scene),
                   !shotPlan.hasShotText(for: shot) {
                    let placed = edit.placements.contains { $0.shotID == shot.id }
                    plan = Waiting(
                        area: scene.name,
                        title: "“\(shot.name)” has no plan yet",
                        reason: placed ? "It holds its place in the scene as a storyboard card."
                            : ShotPlan.emptyShotMessage,
                        link: "Plan shot",
                        action: .plan(scene.id, shot.id)
                    )
                }
            }
            let duration = SceneRowSummary.recordedDuration(scene, edit: edit, media: media)
            let facts = SceneRowSummary(scene: scene, edit: edit, duration: duration)
            summary.scenes[scene.id] = Row(facts: facts, movies: movies)
        }
        summary.waiting = [review?.1, plan, castAction(project)].compactMap(\.self)
        return summary
    }

    private static func shotTakes(
        _ project: ProductionProject,
        scene: PrevisScene,
        shot: Shot,
        takes: [TakeRecord],
        chosen: String?
    ) -> (result: Result?, chosen: URL?) {
        var newest: Result?
        var movie: URL?
        for (index, take) in takes.enumerated() {
            guard take.execution.state == .done, let output = take.playableOutput,
                  let url = try? project.reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: take.id)
            else { continue }
            if take.id.uuidString == chosen { movie = url }
            guard output.downloadedAt >= newest?.date ?? .distantPast else { continue }
            let caption = take.request.reviewedPrompt.isEmpty ? shot.prompt?.text : take.request.reviewedPrompt
            newest = Result(
                scene: scene,
                shot: shot,
                url: url,
                date: output.downloadedAt,
                label: "\(scene.name) · \(shot.name) · take \(index + 1)",
                caption: caption ?? shot.name
            )
        }
        for result in shot.results {
            guard let url = project.mediaURL(for: result),
                  let date = try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                  date >= newest?.date ?? .distantPast else { continue }
            newest = Result(
                scene: scene,
                shot: shot,
                url: url,
                date: date,
                label: "\(scene.name) · \(shot.name) · \(result.kind)",
                caption: shot.prompt?.text ?? shot.name
            )
        }
        return (newest, movie)
    }

    private static func castAction(_ project: ProductionProject) -> Waiting? {
        if let asset = project.assets.first(where: { !$0.picturesNeedingCut.isEmpty }) {
            let count = asset.picturesNeedingCut.count
            let scenes = project.scenes.count { !asset.usedShots(in: $0).isEmpty }
            let usage = scenes == 0 ? "" : "Used by \(scenes) \(scenes == 1 ? "scene" : "scenes"). "
            return Waiting(
                area: "Cast & World",
                title: "\(asset.title): \(count) reference \(count == 1 ? "picture needs" : "pictures need") a cut",
                reason: usage + "A background left in a picture can replace the room in a take.",
                link: "Review pictures",
                action: .cast(asset.id)
            )
        }
        if project.assets.isEmpty {
            return Waiting(
                area: "Cast & World",
                title: "Add the first member of Cast & World",
                reason: "Every scene in this project can use it.",
                link: "Add asset",
                action: .cast(nil)
            )
        }
        return nil
    }
}
