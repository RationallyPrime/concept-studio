import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

/// The original choice stays pinned even if the editor later chooses a different take.
struct RestyleSource: Codable, Equatable {
    let shotID: ShotID
    let takeID: UUID
    let digest: String

    static let edgeRole = "restyleEdges"

    @MainActor func guide(
        project: ProductionProject, sceneID: SceneID, frames: Int, temporary: URL
    ) async throws -> TakeInput {
        let take = try project.take(sceneID: sceneID, shotID: shotID, id: takeID)
        guard let output = take.completedMovie, output.digest == digest, let media = output.media,
              TakeRepair.onShotGrid(media), media.frameCount == frames else {
            throw StudioError.message("Restyle needs the original take and its full duration. Check the shot length.")
        }
        let movie = try project.reviewMovieURL(output, sceneID: sceneID, shotID: shotID, takeID: takeID)
        guard try await Task.detached(operation: { try RunArtifacts.sha256(of: movie) }).value == digest else {
            throw StudioError.message("The original movie changed. Restore the chosen take before restyling.")
        }
        try FileManager.default.createDirectory(at: temporary, withIntermediateDirectories: true)
        let url = temporary.appendingPathComponent("edges.mp4")
        try await RestyleEdges.write(movie: movie, to: url, frames: frames, width: media.width, height: media.height)
        return try project.retainTakeInput(
            url, role: Self.edgeRole, slot: H3CockpitGraph.Branch.controlVideo.rawValue,
            sourceID: "\(sceneID)/\(shotID)/\(takeID)/\(digest)", socket: .init(node: "100", input: "video")
        )
    }
}

extension ProductionProject {
    @MainActor func restyleDraft(
        from take: TakeRecord, in scene: PrevisScene, style: String, adapterFolder: (UUID) throws -> URL
    ) throws -> TakeDraft {
        let look = style.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !look.isEmpty else { throw StudioError.message("Describe the new look.") }
        guard try edit(for: scene.id).chosenTakeByShot[take.shotID] == take.id.uuidString,
              take.request.renderModel != .ltx25, let output = take.completedMovie, let media = output.media,
              TakeRepair.onShotGrid(media), media.frameCount == take.request.expectedFrameCount else {
            throw StudioError.message("Choose a finished H3 take for this shot before restyling.")
        }
        let title = take.setup?.shot.name ?? scene.shots.first { $0.id == take.shotID }?.name ?? "Shot"
        var draft = try draft(from: take, named: "\(title) · Restyle", in: scene, adapterFolder: adapterFolder)
        draft.plan.restyle = RestyleSource(shotID: take.shotID, takeID: take.id, digest: output.digest)
        draft.plan.controls[ShotPlan.style.fieldID] = .string(look)
        draft.plan.controls[H3CockpitFieldAddress(node: "102", input: "strength").fieldID] = .double(0.85)
        draft.plan.branches.remove(.controlVideo)
        draft.plan.timedGuide = nil
        for endpoint in ShotFrameEndpoint.allCases {
            draft.plan.setSource(.none, for: endpoint)
        }
        return draft
    }
}
