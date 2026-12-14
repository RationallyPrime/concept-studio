import ConceptCore
import SwiftUI

/// The assistant's reading of the sample pictures: where the training first shows, where it first
/// gets worse, and the cells each claim rests on. It chooses nothing and stops nothing.
struct SampleReadingView: View {
    @Bindable var workspace: GPUWorkspace
    let grid: SampleGrid
    let endpoint: () throws -> ResolvedEndpoint
    let show: (Int) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Button(workspace.sampleReading == nil ? "Ask the assistant to read these pictures" : "Read again") {
                    Task { await ask() }
                }
                .disabled(workspace.isReadingSamples)
                if workspace.isReadingSamples { ProgressView().controlSize(.small) }
            }
            Text("Sends up to \(SampleGridCritic.rowLimit) rows of these pictures to your assistant model.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            if !workspace.sampleReadingNote.isEmpty { StudioNotice(workspace.sampleReadingNote) }
            if let reading = workspace.sampleReading, reading.grid == grid.runID { result(reading) }
        }
    }

    private func ask() async {
        do {
            try await workspace.readSampleGrid(endpoint: endpoint())
        } catch {
            workspace.sampleReadingNote = error.localizedDescription
        }
    }

    @ViewBuilder private func result(_ reading: SampleGridReading) -> some View {
        let verdict = reading.verdict
        if let step = verdict.firstGainStep {
            finding(
                "Among the inspected rows, the first gain is at step \(step).", verdict.firstGainReason,
                verdict.firstGainCells, reading
            )
        } else {
            Text("The assistant saw no clear gain in the pictures it compared.")
        }
        if let step = verdict.firstRegressionStep {
            finding(
                "Among the inspected rows, the first regression is at step \(step).", verdict.firstRegressionReason,
                verdict.firstRegressionCells, reading
            )
            if let earlier = reading.earlier {
                HStack {
                    Text(
                        "Step \(earlier.step) is the last inspected row before that."
                            + (earlier.checkpoint == nil ? " Its checkpoint is no longer saved." : "")
                    )
                    Button("Show step \(earlier.step)") { show(earlier.step) }
                }
            }
        } else if verdict.firstGainStep != nil {
            Text("It saw no regression in the pictures it compared.")
        }
        Text(footnote(reading)).font(.callout).foregroundStyle(StudioStyle.supportingText)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func finding(
        _ title: String, _ reason: String, _ cells: [String], _ reading: SampleGridReading
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.callout.weight(.semibold))
            Text(reason).fixedSize(horizontal: false, vertical: true)
            Text(
                "Looked at: " + cells.compactMap { cell in
                    reading.shown[cell].map { "step \($0.step) · \(SampleGridPlan.column($0.column))" }
                }.joined(separator: "; ")
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
    }

    private func footnote(_ reading: SampleGridReading) -> String {
        let judged = "The assistant inspected \(reading.inspectedCount) of \(reading.shown.count) pictures sent."
        let missing = reading.holes.isEmpty ? "" : " \(reading.holes.count) pictures were unavailable."
        return judged + missing + " Keeping a checkpoint and stopping are yours to decide."
    }
}
