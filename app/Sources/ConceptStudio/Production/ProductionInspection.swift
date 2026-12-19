import AVFoundation
import Foundation
import PrevisCore
import ShotsMedia

/// What the production commands print. Paths, endpoints and prompts never appear here.
enum ProductionInspection {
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

    /// `inFrame` and `outFrameExclusive` count the chosen take's own frames. The timeline pair counts the cut's
    /// 24 fps frames. A take at another rate has a different number of each.
    struct Placement: Encodable {
        let id: UUID
        let shotID: String
        let takeID: String?
        let inFrame: Int
        let outFrameExclusive: Int
        let sourceFrameCount: Int
        let timelineStartFrame: Int
        let timelineEndFrameExclusive: Int
        let issue: String?
        let finish: String?
    }

    struct Scene: Encodable {
        let id: String
        let name: String
        let revision: String
        let frameRate: Int
        let durationFrames: Int
        let loudness: String
        let shots: [ShotSummary]
        let placements: [Placement]
    }

    struct Project: Encodable {
        let name: String
        var scenes: [Scene] = []
        let unreadableScenes: [String: String]
    }

    /// The result of `choose` or `trim`: the scene as it is after the change, or as it would be when not saved.
    struct Change: Encodable {
        let saved: Bool
        let previousRevision: String
        let movedTrims: [String]
        let scene: Scene
    }

    static func project(_ project: ProductionProject) async throws -> Project {
        var result = Project(
            name: project.name,
            unreadableScenes: Dictionary(uniqueKeysWithValues: project.brokenScenes.map { ($0.id, $0.reason) })
        )
        for scene in project.scenes {
            try await result.scenes.append(self.scene(scene, edit: project.edit(for: scene.id), in: project))
        }
        return result
    }

    static func scene(_ scene: PrevisScene, edit: SceneEdit, in project: ProductionProject) async throws -> Scene {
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
                id: resolved.id, shotID: saved.shotID, takeID: edit.chosenTakeByShot[saved.shotID],
                inFrame: resolved.inFrame, outFrameExclusive: resolved.outFrameExclusive,
                sourceFrameCount: resolved.frameCount,
                timelineStartFrame: editFrame(resolved.offset),
                timelineEndFrameExclusive: editFrame(resolved.offset + resolved.duration),
                issue: resolved.issue, finish: resolved.finishStatus
            )
        }
        return try Scene(
            id: scene.id, name: scene.name, revision: edit.revision(), frameRate: FrameGrid.fps,
            durationFrames: editFrame(cut.duration), loudness: (edit.loudness ?? .noChange).rawValue,
            shots: shots, placements: placements
        )
    }

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let json = try String(data: encoder.encode(value), encoding: .utf8) else {
            throw StudioError.message("The saved cut could not be encoded as UTF-8.")
        }
        return json
    }

    /// Placements are laid out in whole edit frames, so this is exact.
    private static func editFrame(_ time: CMTime) -> Int {
        Int(time.convertScale(Int32(FrameGrid.fps), method: .default).value)
    }
}
