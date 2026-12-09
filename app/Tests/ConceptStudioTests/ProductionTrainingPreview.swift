@testable import ConceptStudio
import Foundation

extension PreviewRenderTests {
    func captureProductionTraining(
        session: StudioSession, adapter: StudioProject, output: URL, filter: Set<String>,
        captures: inout [[String: String]]
    ) async throws {
        guard filter.isEmpty || filter.contains("production-training") else { return }
        var project = adapter
        for index in project.images.indices {
            let name = project.images[index].url.deletingPathExtension().lastPathComponent
            if let caption = DemoProject.preparedCaptions[name] {
                project.images[index].caption = "NORA7, a person, " + caption
            }
        }
        session.project = project
        session.workspace = .training
        session.step = .review
        try reviewCompState(session)
        try await capture(
            "production-training",
            view: StudioRootView(session: session),
            output: output,
            filter: filter,
            captures: &captures,
            settleFor: .milliseconds(500)
        )
    }
}
