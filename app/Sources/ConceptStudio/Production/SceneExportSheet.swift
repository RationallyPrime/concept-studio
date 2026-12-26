import PrevisCore
import ShotsMedia
import SwiftUI

struct SceneExportSheet: View {
    let session: StudioSession
    let cut: SceneCut
    let mode: SceneExportMode
    let codec: SceneCodec
    var project: ProductionProject?
    var scene: PrevisScene?
    var edit: SceneEdit?
    @Environment(\.dismiss) private var dismiss
    @Binding var target: LoudnessTarget
    let didExport: (URL) -> Void
    @State private var measured: (target: LoudnessTarget, value: SceneLoudness)?
    @State private var allowGaps = false
    @State private var writing: Task<Void, Never>?
    @State private var provenance: SceneDeliveryProvenance?
    @State private var spoken = SceneSpokenLines()
    @AppStorage("ConceptStudio.exportSubtitles") private var includesSubtitles = false

    private var provenanceTaskKey: String {
        guard let project, let scene, let edit else { return "" }
        let placementKey = cut.placements.map {
            "\($0.id.uuidString):\($0.url?.path ?? "gap"):\($0.inFrame)-\($0.outFrameExclusive)"
        }.joined(separator: "|")
        let header = "\(project.id.uuidString):\(scene.id):\(mode.rawValue):\(codec.rawValue):\(edit.placements.count)"
        return "\(header):\(placementKey)"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Export \(cut.name)").font(.system(size: 24, weight: .bold)).lineLimit(2)
            Text(summary).font(.callout).foregroundStyle(InstantPrint.inkSecondary)
            if !missing.isEmpty {
                VStack(alignment: .leading, spacing: 7) {
                    Label("Missing media", systemImage: "exclamationmark.circle").font(.headline)
                    ScrollView {
                        VStack(alignment: .leading, spacing: 5) {
                            ForEach(missing, id: \.self) { Text($0).textSelection(.enabled) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .frame(maxHeight: 100)
                    if mode == .fcpxml {
                        Toggle("Keep these placements as named, timed gaps", isOn: $allowGaps)
                    } else {
                        Text("Choose or restore these takes before exporting.").font(.callout)
                    }
                }.padding(12).background(InstantPrint.attentionWash, in: RoundedRectangle(cornerRadius: 5))
            }
            if !cut.missingFinishes.isEmpty {
                VStack(alignment: .leading, spacing: 5) {
                    Text("These shots will be exported without the finish you asked for.").font(.headline)
                    ForEach(Array(cut.missingFinishes.enumerated()), id: \.offset) { Text($0.element) }
                    Text("Queue it from each shot’s placement options in Edit, or export without it.").font(.callout)
                }.fixedSize(horizontal: false, vertical: true)
            }
            if let provenance {
                SceneDeliveryProvenanceSection(report: provenance)
            }
            subtitles
            Picker("Loudness target", selection: $target) {
                ForEach(LoudnessTarget.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.disabled(writing != nil)
            if let measure = currentMeasurement {
                metrics(measure)
            } else if canMeasure {
                HStack { ProgressView().controlSize(.small); Text("Measuring the trimmed scene…") }
            }
            Divider()
            HStack {
                if writing != nil {
                    ProgressView().controlSize(.small)
                    Text("Exporting on this Mac…")
                }
                Spacer()
                Button(writing == nil ? "Cancel" : "Cancel export") {
                    if let writing { writing.cancel() } else { dismiss() }
                }.keyboardShortcut(.cancelAction)
                Button("Choose folder…") { export() }.buttonStyle(.borderedProminent)
                    .tint(InstantPrint.developerButton).keyboardShortcut(.defaultAction)
                    .disabled(currentMeasurement == nil || !canMeasure || writing != nil)
            }
        }
        .foregroundStyle(InstantPrint.ink).padding(22).frame(width: project == nil ? 480 : 560)
        .background(InstantPrint.paper).environment(\.colorScheme, .light)
        .task(id: provenanceTaskKey) {
            guard let project, let scene, let edit else {
                provenance = nil
                return
            }
            spoken = (try? project.spokenLines(in: scene, edit: edit)) ?? SceneSpokenLines()
            provenance = project.deliveryProvenance(
                scene: scene, edit: edit, cut: cut, exportMode: mode, exportCodec: codec
            )
        }
        .task(id: canMeasure ? target : nil) { await measure() }
        .onDisappear { writing?.cancel() }
        .interactiveDismissDisabled(writing != nil)
    }

    @ViewBuilder private var subtitles: some View {
        let count = SceneSubtitles(cut, lines: spoken.lines).cues.count
        if count > 0 {
            VStack(alignment: .leading, spacing: 4) {
                Toggle(isOn: $includesSubtitles) {
                    Text("Subtitles as an .srt file") + Text(count == 1 ? " · 1 line" : " · \(count) lines")
                        .foregroundStyle(InstantPrint.inkSecondary)
                }.disabled(writing != nil)
                Group {
                    Text("Timed to the marks in Blockout, not to the voices. Watch the scene once with them on.")
                    if !spoken.borrowed.isEmpty {
                        Text("Older takes kept no lines. Using Blockout’s lines as they are now for "
                            + spoken.borrowed.formatted() + ".")
                    }
                }.font(.caption).foregroundStyle(InstantPrint.inkSecondary)
            }.fixedSize(horizontal: false, vertical: true)
        }
    }

    private var summary: String {
        let format = mode == .fcpxml ? "FCPXML + media copies" : codec.rawValue
        return "\(mode.rawValue) · \(format) · \(cut.placements.count) placements"
    }

    private var missing: [String] {
        cut.placements.enumerated().compactMap { index, placement in
            placement.issue.map { "\(index + 1). \(placement.name) — \($0)" }
        }
    }

    private var canMeasure: Bool {
        missing.isEmpty || mode == .fcpxml && allowGaps
    }

    private var currentMeasurement: SceneLoudness? {
        measured?.target == target ? measured?.value : nil
    }

    private func metrics(_ measure: SceneLoudness) -> some View {
        Grid(alignment: .trailing, horizontalSpacing: 18, verticalSpacing: 7) {
            GridRow { Color.clear.gridCellUnsizedAxes(.vertical); Text("Before"); Text("After gain") }
            GridRow {
                Text("Integrated loudness").gridColumnAlignment(.leading)
                Text(reading(measure.beforeLUFS, unit: "LUFS", peak: measure.beforePeakDB))
                Text(reading(measure.afterLUFS, unit: "LUFS", peak: measure.afterPeakDB))
            }
            GridRow {
                Text("Sample peak")
                Text(reading(measure.beforePeakDB, unit: "dBFS", peak: measure.beforePeakDB))
                Text(reading(measure.afterPeakDB, unit: "dBFS", peak: measure.afterPeakDB))
            }
            GridRow {
                Text("Scene gain")
                Text(measure.gainDB.formatted(.number.precision(.fractionLength(1))) + " dB")
                    .gridCellColumns(2)
            }
        }.monospacedDigit().font(.callout)
    }

    private func reading(_ reading: Double?, unit: String, peak: Double?) -> String {
        guard let reading else { return peak == nil ? "Silent" : "No reading" }
        return reading.formatted(.number.precision(.fractionLength(1))) + " " + unit
    }

    private func measure() async {
        guard canMeasure else { return }
        let selected = target
        do {
            try SceneExport.validate(cut, mode: mode, allowGaps: allowGaps)
            let value = try await SceneLoudness.measure(cut, target: selected)
            try Task.checkCancellation()
            measured = (selected, value)
        } catch {
            if !Task.isCancelled { fail(error) }
        }
    }

    private func export() {
        guard let measure = currentMeasurement, canMeasure, writing == nil,
              let folder = ProjectAccess.chooseFolder(prompt: "Export here") else { return }
        writing = Task {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer {
                if accessed { folder.stopAccessingSecurityScopedResource() }
                writing = nil
            }
            do {
                let output = try await SceneExport.write(
                    cut, mode: mode, codec: codec, gainDB: measure.gainDB, allowGaps: allowGaps,
                    lines: includesSubtitles ? spoken.lines : [:], to: folder
                )
                if let project, let scene, let provenance {
                    _ = try? project.saveLocalDeliveryProvenanceReceipt(
                        provenance,
                        sceneID: scene.id,
                        exportedStem: output.deletingPathExtension().lastPathComponent
                    )
                }
                session.telemetry.record(.sceneExported(outcome: .succeeded))
                didExport(output)
                dismiss()
            } catch {
                session.telemetry.record(.sceneExported(outcome: Task.isCancelled ? .cancelled : .failed))
                if Task.isCancelled { dismiss() } else {
                    session.telemetry.record(.operationFailed(
                        operation: .sceneExport,
                        error: TelemetryErrorKind(error)
                    ))
                    DevTrace.shared.failure("scene export", error)
                    fail(error)
                }
            }
        }
    }

    private func fail(_ error: Error) {
        dismiss()
        session.errorMessage = StudioSession.describe(error)
    }
}
