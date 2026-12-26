import ConceptCore
@testable import ConceptStudio
import Foundation
import SwiftUI
import Testing

extension PreviewRenderTests {
    func captureUseInFilm(output: URL, filter: Set<String>, captures: inout [[String: String]]) async throws {
        guard filter.isEmpty || filter.contains("result-use-in-film") || filter.contains("use-in-film") else { return }
        let root = temporaryTestDirectory("UseInFilm")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        let project = try ProductionProject.create(at: root, name: "City Lights")
        session.production = project
        session.adapterID = UUID()
        let row = try #require(ModelTable.shared.models.first { $0.id == "minimax-h3" })
        let run = TrainingRun(
            runID: "concept-1", trainer: row.trainer, datasetRepo: "fixture", datasetContainsVideo: false,
            paramsJSON: JSONValue.object(["base_model": .string(row.modelRef)]).pythonDumpsData(),
            volumeID: "fixture", startedAt: .now, updatedAt: .now,
            result: TrainingResult(
                runID: "concept-1", outputRepo: "your-name/nora7-lora", destination: .hub, volumeID: "fixture",
                state: .pushed(repo: "your-name/nora7-lora")
            ), podSpendAtStart: 0
        )
        session.gpu.runHistory = [run]
        try await capture(
            "result-use-in-film",
            view: VStack(alignment: .leading, spacing: 16) {
                TrainingResultSection(state: run.result?.state, busy: false) {}
                UseTrainedModelButton(session: session)
            }.padding(24).frame(maxHeight: .infinity, alignment: .top),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("section", CGSize(width: 760, height: 260))]
        )
        var trained = try #require(session.trainedModel)
        trained.name = "NORA7"
        try await capture(
            "use-in-film",
            view: LinkTrainedModelSheet(session: session, project: project, trained: trained, destination: nil),
            output: output, filter: filter, captures: &captures,
            renderSizes: [("sheet", CGSize(width: 440, height: 220))]
        )
    }
}
