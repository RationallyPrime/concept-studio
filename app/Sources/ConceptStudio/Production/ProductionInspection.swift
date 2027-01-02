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
        /// What the director approved before a dedicated rental ran this attempt. Absent when none was recorded.
        let approvedHourlyRate: Double?
        let appliedJobCap: Double?
        let authorizedCeiling: Double?
        /// The director's standing verdict and its reason. Absent when there is none.
        let verdict: String?
        let verdictReason: String?
        /// What has changed in Cast & World since. Absent when the take never recorded what it used.
        let changedSince: [String]?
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

    /// One row of Studio's Render costs. Provider and job identifiers stay out of the output.
    struct SpendLine: Encodable {
        let id: UUID
        let sceneID: String
        let shotID: String
        let title: String
        let operation: String
        let state: ComputeJob.State
        let date: Date
        let estimatedCost: Double?
        let chosen: Bool
    }

    struct Spend: Encodable {
        let name: String
        let currency: String
        let knownEstimate: Double?
        let perChosenTake: Double?
        let incomplete: Bool
        let lines: [SpendLine]
    }

    /// The Render costs report, from the receipts in the project. Studio's Compute queue is not read, so an
    /// attempt that has no receipt yet is absent.
    static func spend(_ project: ProductionProject) -> Spend {
        let report = ProductionSpend(project, jobs: [])
        return Spend(
            name: project.name, currency: "USD", knownEstimate: report.known, perChosenTake: report.perChoice,
            incomplete: report.incomplete,
            lines: report.lines.map { line in
                SpendLine(
                    id: line.id, sceneID: line.scene, shotID: line.shot, title: line.title,
                    operation: line.operation, state: line.state, date: line.date, estimatedCost: line.estimate,
                    chosen: line.chosen
                )
            }
        )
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
            let takes = try records.takes.map { try attempt($0, scene: scene.id, in: project) }
            return ShotSummary(
                id: shot.id, name: shot.name, chosenTakeID: edit.chosenTakeByShot[shot.id],
                takes: takes, unreadableTakes: records.unreadable
            )
        }
        return try Scene(
            id: scene.id, name: scene.name, revision: edit.revision(), frameRate: FrameGrid.fps,
            durationFrames: editFrame(cut.duration), loudness: (edit.loudness ?? .noChange).rawValue,
            shots: shots, placements: placements(edit: edit, cut: cut)
        )
    }

    static func attempt(_ take: TakeRecord, scene: SceneID, in project: ProductionProject) throws -> Attempt {
        let verdict = try project.verdict(sceneID: scene, take: take)
        return Attempt(
            id: take.id, state: take.execution.state, estimatedCost: take.cost.gpuCost,
            currency: take.cost.currency, basis: take.cost.basis,
            serverlessDelayMS: take.cost.serverlessDelayMS,
            serverlessExecutionMS: take.cost.serverlessExecutionMS,
            approvedHourlyRate: take.cost.approvedHourlyRate, appliedJobCap: take.cost.appliedJobCap,
            authorizedCeiling: take.cost.authorizedCeiling,
            verdict: verdict?.decision.rawValue, verdictReason: verdict?.reason,
            changedSince: project.changedAppearances(since: take)
        )
    }

    static func placements(edit: SceneEdit, cut: SceneCut) -> [Placement] {
        zip(edit.placements, cut.placements).map { saved, resolved in
            Placement(
                id: resolved.id, shotID: saved.shotID, takeID: edit.chosenTakeByShot[saved.shotID],
                inFrame: resolved.inFrame, outFrameExclusive: resolved.outFrameExclusive,
                sourceFrameCount: resolved.frameCount,
                timelineStartFrame: editFrame(resolved.offset),
                timelineEndFrameExclusive: editFrame(resolved.offset + resolved.duration),
                issue: resolved.issue, finish: resolved.finishStatus
            )
        }
    }

    struct SceneSummary: Encodable {
        let id: String
        let name: String
        let revision: String
        let shots: Int
        let shotsWithAChosenTake: Int
        let placements: Int
    }

    /// A film's scenes without their takes, short enough to read before choosing one to inspect.
    struct Overview: Encodable {
        let name: String
        let scenes: [SceneSummary]
        let unreadableScenes: [String: String]
    }

    static func overview(_ project: ProductionProject) throws -> Overview {
        try Overview(
            name: project.name,
            scenes: project.scenes.map { scene in
                let edit = try project.edit(for: scene.id)
                return try SceneSummary(
                    id: scene.id, name: scene.name, revision: edit.revision(), shots: scene.shots.count,
                    shotsWithAChosenTake: scene.shots.count { edit.chosenTakeByShot[$0.id] != nil },
                    placements: edit.placements.count
                )
            },
            unreadableScenes: Dictionary(uniqueKeysWithValues: project.brokenScenes.map { ($0.id, $0.reason) })
        )
    }

    static func json(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        encoder.dateEncodingStrategy = .iso8601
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
