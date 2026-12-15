import AppKit
import ConceptCore
import SwiftUI

/// The switch that turns sample pictures on for the next run, with what it costs and why a model
/// that cannot draw them does not offer it.
struct SampleSwitch: View {
    @Bindable var workspace: GPUWorkspace

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle("Draw sample pictures at each checkpoint", isOn: $workspace.samplesEnabled)
                .disabled(!workspace.samplesSupported || workspace.isBusy || workspace.isTraining)
            Text(explanation).font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var explanation: String {
        guard workspace.samplesSupported else {
            return "\(workspace.effectiveModelRow.displayName) cannot draw sample pictures while it trains."
        }
        guard workspace.samplesEnabled else {
            return "Four fixed pictures before training and at every checkpoint, so you can see where the "
                + "likeness arrives and where it starts to slip."
        }
        return workspace.sampleOverhead
    }
}

/// One row per checkpoint, one column per fixed prompt. The same prompt and seed run down a column,
/// so what changes from row to row is the training.
struct SampleGridView: View {
    @Bindable var workspace: GPUWorkspace
    /// The assistant model that reads the pictures when the user asks.
    let endpoint: () throws -> ResolvedEndpoint
    @State private var chosen: Int?
    @State private var confirmingStop = false
    @State private var selectedSource: SampleGrid.Source?

    var body: some View {
        StudioSection(
            title: "Sample pictures",
            subtitle: "The same four prompts and the same seed at every checkpoint."
        ) {
            if let grid = workspace.sampleGrid, workspace.sampleGridSource == workspace.currentSampleSource,
               grid.sampleEvery > 0 || grid.rows.contains(where: hasPicture) {
                gridBody(grid)
            } else {
                Text(
                    workspace.sampleGridNote.isEmpty
                        ? "This run draws no sample pictures. Turn them on in Training before the next run."
                        : workspace.sampleGridNote
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            Button("Refresh sample pictures", systemImage: "arrow.clockwise") {
                Task { await workspace.refreshSampleGrid() }
            }
        }
        .task(id: workspace.currentSampleSource) {
            chosen = nil
            confirmingStop = false
            selectedSource = nil
            while !Task.isCancelled {
                await workspace.refreshSampleGrid()
                try? await Task.sleep(for: .seconds(20))
            }
        }
    }

    private func hasPicture(_ row: SampleGrid.Row) -> Bool {
        row.cells.contains { $0.path != nil }
    }

    @ViewBuilder private func gridBody(_ grid: SampleGrid) -> some View {
        if !workspace.sampleGridNote.isEmpty { StudioNotice(workspace.sampleGridNote) }
        if grid.rows.contains(where: { $0.cells.contains(where: \.isMovie) }) {
            Text("For video samples, the grid and the assistant use the first frame only.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
        let columns = grid.rows.map(\.cells.count).max() ?? 0
        ScrollView(.horizontal) {
            Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
                GridRow {
                    Text("")
                    ForEach(0 ..< columns, id: \.self) { index in
                        Text(SampleGridPlan.column(index)).font(.callout.weight(.semibold))
                            .help(grid.prompts.indices.contains(index) ? grid.prompts[index] : "")
                    }
                }
                ForEach(grid.rows) { row in
                    GridRow {
                        rowLabel(row)
                        ForEach(row.cells, id: \.prompt) { cell in picture(cell, row: row) }
                    }
                }
            }
        }
        if grid.missingPictures > 0 {
            Text(
                "\(grid.missingPictures) pictures this run should have drawn are missing. An empty cell is "
                    + "a picture that does not exist, not one still loading."
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
        if let row = grid.rows.first(where: { $0.step == chosen }) { chosenRow(row) }
        Divider()
        SampleReadingView(workspace: workspace, grid: grid, endpoint: endpoint) { chosen = $0 }
    }

    private func rowLabel(_ row: SampleGrid.Row) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(row.title).font(.callout.weight(.semibold))
            Text(
                row.base ? "The untrained model"
                    : row.checkpoint == nil ? "Checkpoint removed" : row.kept ? "Kept" : "Checkpoint saved"
            )
            .font(.caption).foregroundStyle(StudioStyle.supportingText)
        }
        .frame(width: 130, alignment: .leading)
    }

    private func picture(_ cell: SampleGrid.Cell, row: SampleGrid.Row) -> some View {
        Button { chosen = row.step } label: {
            Group {
                if let path = cell.path, let file = workspace.samplePictures[path],
                   let image = NSImage(contentsOf: file) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else {
                    let failed = cell.path.map {
                        workspace.unavailableSamples.contains($0) || workspace.samplePictures[$0] != nil
                    } ?? false
                    Text(cell.path == nil ? "No picture" : failed ? "Cannot read sample" : "Loading")
                        .font(.caption).foregroundStyle(StudioStyle.supportingText)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.primary.opacity(0.06))
                }
            }
            .frame(width: 150, height: 150)
            .overlay {
                if chosen == row.step { Rectangle().stroke(StudioStyle.accent, lineWidth: 2) }
            }
        }
        .buttonStyle(.plain)
        .accessibilityLabel(
            "\(row.title), \(SampleGridPlan.column(cell.prompt))"
                + (cell.path == nil ? ", no picture" : "")
        )
    }

    private func chosenRow(_ row: SampleGrid.Row) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            if let checkpoint = row.checkpoint {
                Text("\(row.title) is the checkpoint \((checkpoint as NSString).lastPathComponent).")
                    .textSelection(.enabled)
                HStack {
                    Button(row.kept ? "Kept" : "Keep this checkpoint") {
                        Task { await workspace.keepCheckpoint(row) }
                    }
                    .disabled(row.kept || workspace.isStopping)
                    if let source = workspace.sampleStopTarget {
                        Button("Keep it and stop the cloud GPU") {
                            selectedSource = source
                            confirmingStop = true
                        }
                        .disabled(workspace.isStopping || workspace.resultNeedsSaving)
                    }
                }
                if workspace.resultNeedsSaving {
                    Text(
                        "This run has a finished result that is not saved yet. Save it first; stopping without "
                            + "it is done with Stop everything."
                    )
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            } else {
                Text(
                    row.base ? "These pictures are the model before training. There is no checkpoint to keep."
                        : "\(row.title) has pictures but its checkpoint is gone: the trainer keeps only its most "
                        + "recent ones. Keep a checkpoint while it is still listed."
                )
                .foregroundStyle(StudioStyle.supportingText)
            }
        }
        .confirmationDialog(
            "Keep \(row.title) and stop the cloud GPU?", isPresented: $confirmingStop, titleVisibility: .visible
        ) {
            if let selectedSource {
                Button("Keep and stop") {
                    Task { await workspace.keepAndStop(row, confirmed: selectedSource) }
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(
                "Training ends where it is. The kept checkpoint stays on this run's saved storage, which "
                    + "keeps its storage charge. The cloud GPU is stopped only after the checkpoint is kept."
            )
        }
    }
}
