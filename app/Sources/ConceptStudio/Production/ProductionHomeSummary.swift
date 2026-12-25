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
        case failure(SceneID, ShotID)
        case review(PrevisScene, Shot, [TakeRecord], UUID)
    }

    struct Waiting {
        let area: String
        let title: String
        let reason: String
        let link: String
        let action: Action
        let date: Date
        let key: String
        let revision: [String]
        var keep: String?

        /// A decision applies to this set of delivered takes or this failed attempt only.
        func hide(in defaults: UserDefaults, until: Date = .distantFuture) {
            defaults.set(["revision": revision, "until": until], forKey: key)
        }

        func hiddenUntil(in defaults: UserDefaults) -> Date? {
            guard let saved = defaults.dictionary(forKey: key),
                  saved["revision"] as? [String] == revision else { return nil }
            return saved["until"] as? Date
        }
    }

    var newest: Result?
    var scenes: [SceneID: Row] = [:]
    var waiting: [Waiting] = []
    var nextReminder: Date?
    /// Takes whose file could not be read; they are left out of every count here.
    var unreadableTakes = 0

    @MainActor static func load(
        _ project: ProductionProject,
        defaults: UserDefaults,
        now: Date = Date()
    ) async throws -> Self {
        var summary = Self()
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
                summary.collectDecisions(
                    projectID: project.id, scene: scene, shot: shot, takes: takes, edit: edit,
                    playable: matched.playable, defaults: defaults, now: now
                )
            }
            let duration = SceneRowSummary.recordedDuration(scene, edit: edit, media: media)
            let facts = SceneRowSummary(scene: scene, edit: edit, duration: duration)
            summary.scenes[scene.id] = Row(facts: facts, movies: movies)
        }
        summary.waiting.sort { $0.date > $1.date }
        return summary
    }

    private static func shotTakes(
        _ project: ProductionProject,
        scene: PrevisScene,
        shot: Shot,
        takes: [TakeRecord],
        chosen: String?
    ) -> (result: Result?, chosen: URL?, playable: [TakeRecord]) {
        var playable: [TakeRecord] = []
        var newest: Result?
        var movie: URL?
        for (index, take) in takes.enumerated() {
            guard take.execution.state == .done, let output = take.playableOutput,
                  let url = try? project.reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: take.id)
            else { continue }
            playable.append(take)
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
        return (newest, movie, playable)
    }

    private mutating func collectDecisions(
        projectID: UUID, scene: PrevisScene, shot: Shot, takes: [TakeRecord], edit: SceneEdit,
        playable: [TakeRecord], defaults: UserDefaults, now: Date
    ) {
        let prefix = "production.decision.\(projectID).\(scene.id).\(shot.id)"
        let chosen = playable.first { $0.id.uuidString == edit.chosenTakeByShot[shot.id] }
        let chosenAt = chosen.flatMap { edit.chosenAtByShot?[shot.id] ?? $0.completedMovie?.downloadedAt }
        if let last = takes.last, last.execution.state == .failed, !last.execution.wasStopped {
            let failedAt = last.execution.failedAt ?? last.execution.observedCompletionAt ?? last.execution.queuedAt
            if failedAt > (chosenAt ?? .distantPast) {
                enqueue(Waiting(
                    area: scene.name, title: "Render failed for “\(shot.name)”",
                    reason: "Open Takes to check what happened before trying again.",
                    link: "Open takes", action: .failure(scene.id, shot.id),
                    date: failedAt,
                    key: prefix + ".failure", revision: [last.id.uuidString, last.execution.attemptID.uuidString]
                ), defaults: defaults, now: now)
            }
        }

        // Seeing an alternative is enough when the shot already has a choice.
        // Several playable takes without a choice still need a decision.
        let needsChoice = chosen == nil && playable.count > 1
        let candidates = needsChoice ? playable : ShotTakeVisits.newTakes(
            in: playable, projectID: projectID, sceneID: scene.id, shotID: shot.id,
            chosen: chosen?.id.uuidString, chosenAt: chosenAt, defaults: defaults
        )
        guard let latest = candidates.max(by: {
            ($0.completedMovie?.downloadedAt ?? .distantPast) < ($1.completedMovie?.downloadedAt ?? .distantPast)
        }), let date = latest.completedMovie?.downloadedAt else { return }
        let keep = chosen.flatMap { current in takes.firstIndex { $0.id == current.id } }.map { "Keep Take \($0 + 1)" }
        let count = candidates.count
        let age = date.formatted(.relative(presentation: .named))
        let noun = count == 1 ? "take" : "takes"
        let reason = needsChoice ? "\(count) takes are ready. Choose one for the edit."
            : "\(count) new \(noun) finished \(age)."
        enqueue(Waiting(
            area: scene.name,
            title: chosen == nil ? "Choose a take for “\(shot.name)”" : "Review new \(noun) for “\(shot.name)”",
            reason: reason, link: "Review takes", action: .review(scene, shot, takes, latest.id),
            date: date, key: prefix + ".review",
            revision: [chosen?.id.uuidString ?? ""] + playable.map(\.id.uuidString).sorted(),
            keep: keep
        ), defaults: defaults, now: now)
    }

    private mutating func enqueue(_ item: Waiting, defaults: UserDefaults, now: Date) {
        if let until = item.hiddenUntil(in: defaults), until > now {
            if until < nextReminder ?? .distantFuture { nextReminder = until }
        } else {
            waiting.append(item)
        }
    }
}
