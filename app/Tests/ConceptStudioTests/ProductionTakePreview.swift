@testable import ConceptStudio
import Foundation
import Testing

extension PreviewRenderTests {
    func captureTakeReview(
        project: ProductionProject, session: StudioSession, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains("production-take-review") else { return }
        let scene = try #require(project.scenes.first { $0.name == "Rooftop scene" })
        let shot = try #require(scene.shots.dropFirst().first)
        let takes = try project.takes(sceneID: scene.id, shotID: shot.id)
        let selected = try #require(takes.last)
        try await capture(
            "production-take-review",
            view: TakeReview(
                session: session,
                project: project,
                scene: scene,
                shot: shot,
                takes: takes,
                selectedTakeID: selected.id,
                onClose: {},
                onChoose: { _ in }
            ),
            output: output, filter: filter, captures: &captures, settleFor: .seconds(1)
        )
    }
}
