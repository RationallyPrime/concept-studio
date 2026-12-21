import Foundation
import ShotsMedia

/// Headless access to the saved edit. Uses the same cut, gap checks, mix and delivery as the window.
@MainActor enum ProductionCommand {
    static let usage = """
    ConceptStudio production inspect PROJECT
    ConceptStudio production export PROJECT --scene ID --out FOLDER [--codec prores|h264]

    Inspect prints JSON with scene and shot IDs, takes, saved cost estimates and the cut in playback order.
    A repeated placement does not repeat the cost. An absent estimate means unmeasured.
    Export writes one movie to an existing folder using the saved loudness target. Default is ProRes.
    For the installed app, open the project in Studio once, then close it. Export inside the project folder.
    Neither command renders new takes or changes the edit.
    """

    static func run(_ arguments: [String]) async throws -> String {
        if arguments == ["--help"] { return usage }
        guard arguments.count >= 2, !arguments[1].isEmpty else { throw StudioError.message(usage) }
        let folder = URL(fileURLWithPath: arguments[1], isDirectory: true).standardizedFileURL
        let url = projectURL(folder, recents: RecentProjects(preferences: .standard))
        let accessing = url.startAccessingSecurityScopedResource()
        defer { if accessing { url.stopAccessingSecurityScopedResource() } }
        do {
            return try await execute(arguments, at: url)
        } catch let error as CocoaError
            where error.code == .fileReadNoPermission || error.code == .fileWriteNoPermission {
            throw StudioError.message(
                "Open this project in ConceptStudio with File → Open project, then close it and try again. "
                    + "For export, choose an existing output folder inside the project."
            )
        }
    }

    /// Never follow a moved bookmark to a different project than the one named on the command line.
    static func projectURL(_ folder: URL, recents: RecentProjects) -> URL {
        guard let entry = recents.entries.first(where: { $0.path == folder.path }),
              let grant = try? ProjectBookmark.resolve(entry.bookmark),
              grant.url.standardizedFileURL.path == folder.path else { return folder }
        return grant.url
    }

    private static func execute(_ arguments: [String], at url: URL) async throws -> String {
        if arguments.first == "inspect", arguments.count == 2 {
            return try await inspect(ProductionProject.open(at: url))
        }
        guard arguments.first == "export", arguments.count == 6 || arguments.count == 8,
              arguments[2] == "--scene", arguments[4] == "--out", !arguments[5].isEmpty,
              arguments.count == 6 || arguments[6] == "--codec" else { throw StudioError.message(usage) }
        let codec: SceneCodec
        switch arguments.count == 6 ? "prores" : arguments[7] {
        case "prores": codec = .proRes
        case "h264": codec = .h264
        default: throw StudioError.message(usage)
        }
        let project = try ProductionProject.open(at: url)
        try project.requireNotBroken(arguments[3])
        guard let scene = project.scenes.first(where: { $0.id == arguments[3] }) else {
            throw StudioError.message("Use a scene ID from production inspect.")
        }
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        try SceneExport.validate(cut, mode: .movie, allowGaps: false)
        let mix = try await SceneLoudness.measure(cut, target: edit.loudness ?? .noChange)
        let output = try await SceneExport.write(
            cut, mode: .movie, codec: codec, gainDB: mix.gainDB, allowGaps: false,
            to: URL(fileURLWithPath: arguments[5], isDirectory: true)
        )
        return output.path
    }

    private static func inspect(_ project: ProductionProject) async throws -> String {
        struct Attempt: Encodable {
            let id: UUID
            let state: ComputeJob.State
            let estimatedCost: Double?
            let currency: String
            let basis: String
            let serverlessDelayMS: Int?
            let serverlessExecutionMS: Int?
        }
        struct ShotSummary: Encodable {
            let id: String
            let name: String
            let chosenTakeID: String?
            let takes: [Attempt]
            let unreadableTakes: Int
        }
        struct Placement: Encodable {
            let id: UUID
            let shotID: String
            let inFrame: Int
            let outFrameExclusive: Int
            let issue: String?
            let finish: String?
        }
        struct Scene: Encodable {
            let id: String
            let name: String
            let loudness: String
            let shots: [ShotSummary]
            let placements: [Placement]
        }
        struct Inspection: Encodable {
            let name: String
            var scenes: [Scene] = []
            let unreadableScenes: [String: String]
        }
        var result = Inspection(
            name: project.name,
            unreadableScenes: Dictionary(uniqueKeysWithValues: project.brokenScenes.map { ($0.id, $0.reason) })
        )
        for scene in project.scenes {
            let edit = try project.edit(for: scene.id)
            let cut = try await project.resolveCut(scene: scene, edit: edit)
            let shots = try scene.shots.map { shot in
                let records = try project.readableTakes(sceneID: scene.id, shotID: shot.id)
                let takes = records.takes.map { take in
                    Attempt(
                        id: take.id, state: take.execution.state, estimatedCost: take.cost.gpuCost,
                        currency: take.cost.currency, basis: take.cost.basis,
                        serverlessDelayMS: take.cost.serverlessDelayMS,
                        serverlessExecutionMS: take.cost.serverlessExecutionMS
                    )
                }
                return ShotSummary(
                    id: shot.id, name: shot.name, chosenTakeID: edit.chosenTakeByShot[shot.id],
                    takes: takes, unreadableTakes: records.unreadable
                )
            }
            let placements = zip(edit.placements, cut.placements).map { saved, resolved in
                Placement(
                    id: resolved.id, shotID: saved.shotID, inFrame: resolved.inFrame,
                    outFrameExclusive: resolved.outFrameExclusive, issue: resolved.issue, finish: resolved.finishStatus
                )
            }
            result.scenes.append(Scene(
                id: scene.id, name: scene.name, loudness: (edit.loudness ?? .noChange).rawValue,
                shots: shots, placements: placements
            ))
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let json = try String(data: encoder.encode(result), encoding: .utf8) else {
            throw StudioError.message("The saved cut could not be encoded as UTF-8.")
        }
        return json
    }
}
