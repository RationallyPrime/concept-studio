import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

struct AdapterDisplaySummary {
    let triggers: [String]
    var trigger: String? {
        triggers.first
    }

    let kind: String?
    let count: Int
    let finalCount: Int
    let thumbnail: URL?
    let hasClips: Bool

    init(directory: URL) async throws {
        let access = directory.startAccessingSecurityScopedResource()
        defer { if access { directory.stopAccessingSecurityScopedResource() } }
        let job = try Job.load(contentsOf: ProjectFolderKind.adapter.recordURL(in: directory))
        let images = try await StudioProject.loadImages(in: directory.appendingPathComponent("images"))
        triggers = job.concepts.map(\.trigger)
        kind = job.concepts.first?.classNoun
        count = images.count
        finalCount = images.count(where: \.isFinal)
        thumbnail = images.first?.url
        hasClips = images.contains { Sources.isVideo(Sources.suffix(of: $0.id)) }
    }
}

struct SceneRowSummary {
    let storyboard: Bool
    let countLabel: String
    let durationLabel: String?
    let detail: String

    init(scene: PrevisScene, edit: SceneEdit, duration: Double?) {
        let chosen = scene.shots.count { edit.chosenTakeByShot[$0.id] != nil }
        storyboard = !scene.shots.isEmpty && chosen == 0 && scene.shots.allSatisfy {
            ($0.prompt?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? "").isEmpty && $0.results.isEmpty
        }
        let noun = storyboard ? "card" : "shot"
        let count = scene.shots.count
        countLabel = "\(count) \(noun)\(count == 1 ? "" : "s")"
        durationLabel = duration.flatMap { Self.durationLabel(seconds: $0) }
        detail = storyboard ? "Storyboard · " + countLabel
            : [countLabel, durationLabel, "\(chosen) chosen"].compactMap(\.self).joined(separator: " · ")
    }

    static func durationLabel(seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0, let count = Int(exactly: seconds.rounded()) else { return nil }
        return String(format: "%ld:%02ld", count / 60, count % 60)
    }
}

extension ProductionProject {
    var membershipLabel: String {
        "\(scenes.count) \(scenes.count == 1 ? "scene" : "scenes") · \(assets.count) in Cast & World"
    }

    func sceneRowSummary(_ scene: PrevisScene, includeDuration: Bool = true) async throws -> SceneRowSummary {
        let edit = try edit(for: scene.id)
        var media: [ShotID: TakeMedia] = [:]
        if includeDuration {
            for shot in Set(edit.placements.map(\.shotID)) {
                try Task.checkCancellation()
                if let id = edit.chosenTakeByShot[shot].flatMap(UUID.init(uuidString:)) {
                    media[shot] = try? take(sceneID: scene.id, shotID: shot, id: id).playableOutput?.media
                }
            }
        }
        let duration = includeDuration ? SceneRowSummary.recordedDuration(scene, edit: edit, media: media) : nil
        return SceneRowSummary(scene: scene, edit: edit, duration: duration)
    }

    func representativePicture(for scene: PrevisScene? = nil) -> URL? {
        for scene in scene.map({ [$0] }) ?? scenes {
            if let edit = try? edit(for: scene.id) {
                for shot in scene.shots {
                    guard let id = edit.chosenTakeByShot[shot.id].flatMap(UUID.init(uuidString:)),
                          let output = try? take(sceneID: scene.id, shotID: shot.id, id: id).playableOutput,
                          let url = try? reviewMovieURL(output, sceneID: scene.id, shotID: shot.id, takeID: id)
                    else { continue }
                    return url
                }
            }
            for shot in scene.shots {
                if let url = shot.results.reversed().compactMap({ mediaURL(for: $0) }).first { return url }
            }
        }
        return assets.lazy.compactMap { $0.pictures.first.flatMap { try? $0.source(in: directory) } }.first
    }

    func mediaURL(for result: ShotResult) -> URL? {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(result.path, base: directory),
              Sources.mediaSuffixes.contains(Sources.suffix(of: url.lastPathComponent).lowercased()),
              (try? url.resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true else { return nil }
        return url
    }
}
