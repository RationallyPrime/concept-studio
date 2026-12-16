import AppKit
import ConceptCore
import SwiftUI
import UniformTypeIdentifiers

/// Blind review and tally sheet for a saved pruned Ref2VA fitting adapter (`KRA-1594 · F51`).
/// Keeps real dressed target photographs for human judging only, displays held-out and seen tallies
/// separately, never labels appearance results as sizing predictions, and never starts paid runs
/// or publishes checkpoints automatically.
struct FittingExamSheet: View {
    let run: TrainingRun
    let checkpointPath: String
    let projectFolder: URL
    @Environment(\.dismiss) private var dismiss

    @State private var exams: [FittingExam] = []
    @State private var selectedID: UUID?
    @State private var report: FittingExam.TallyReport?
    @State private var revealed: [FittingExam.RevealedPair]?
    @State private var mutating = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private var selectedExam: FittingExam? {
        exams.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Blind fitting exam").font(.title2.bold())
                    Text("\(run.runID) · \(checkpointPath)")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            StudioNotice(FittingExam.limitsNotice, symbol: "info.circle")
            if let errorMessage { StudioNotice(errorMessage, symbol: "exclamationmark.triangle") }
            if let statusMessage {
                Text(statusMessage).font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if exams.isEmpty {
                        Text(
                            "No saved fitting exam yet for this run. Saved partial exams reopen here with "
                                + "blind left/right pairs and optional human-judging targets."
                        )
                        .foregroundStyle(StudioStyle.supportingText)
                    } else {
                        Picker("Saved exam", selection: $selectedID) {
                            ForEach(exams.reversed()) { item in
                                Text("\(item.kind.rawValue.capitalized) · \(item.billableTakeCount) takes")
                                    .tag(Optional(item.id))
                            }
                        }
                        .onChange(of: selectedID) { syncSelection() }
                        if let exam = selectedExam {
                            examDetail(exam)
                        }
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(22)
        .frame(width: 780, height: 640)
        .instantPrintGround()
        .task { reloadExams() }
    }

    private func examDetail(_ exam: FittingExam) -> some View {
        let sheet = exam.blindSheet()
        return VStack(alignment: .leading, spacing: 12) {
            Text(exam.billableSummary).font(.callout)
            Text("Reference order: \(exam.referenceOrder.joined(separator: " → ")) · Targets stay human-judging only.")
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
            ForEach(sheet.pairs) { pair in
                pairCard(pair, exam: exam)
                Divider()
            }
            HStack(spacing: 12) {
                Button("Reveal and tally") { revealExam(exam) }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(mutating || !exam.allOutputsVerified(in: projectFolder))
                Text("Revealing requires every control output and blind choice. Nothing is published automatically.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
            if let report {
                reportSummary(report)
            }
            if let revealed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Revealed pairs").font(.subheadline.bold())
                    ForEach(revealed) { item in
                        let bucket = item.isHeldOut ? "Held-out" : "Trained"
                        Text(
                            "#\(item.pair) [\(bucket)] \(item.customer) · \(item.thing) · "
                                + "\(item.leftCode)=\(item.leftArm.rawValue), "
                                + "\(item.rightCode)=\(item.rightArm.rawValue)"
                        )
                        .font(.caption.monospaced())
                    }
                }
            }
        }
    }

    private func pairCard(_ pair: FittingExam.BlindPair, exam: FittingExam) -> some View {
        let currentChoice = exam.pairChoices.first { $0.left == pair.left && $0.right == pair.right }
        return VStack(alignment: .leading, spacing: 8) {
            Text("Pair \(pair.pair)").font(.subheadline.bold())
            HStack(alignment: .top, spacing: 12) {
                outputColumn(code: pair.left, exam: exam)
                outputColumn(code: pair.right, exam: exam)
                if let targetPath = pair.judgingTargetPath,
                   let targetURL = ReferenceAssetPaths.confinedURL(
                       relativePath: targetPath, in: projectFolder, requireExisting: true
                   ) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("Real target (judging only)").font(.caption.bold())
                        PhotoView(url: targetURL, fill: false)
                            .frame(width: 180, height: 120)
                    }
                }
            }
            HStack(spacing: 8) {
                Button("Prefer \(pair.left)") { pick(pair: pair, chosen: pair.left, in: exam) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice?.chosen == pair.left))
                Button("Prefer \(pair.right)") { pick(pair: pair, chosen: pair.right, in: exam) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice?.chosen == pair.right))
                Button("Neither") { pick(pair: pair, chosen: nil, in: exam) }
                    .buttonStyle(InkSegmentStyle(selected: currentChoice != nil && currentChoice?.chosen == nil))
            }
            .disabled(exam.revealedAt != nil || mutating)
        }
    }

    private func outputColumn(code: String, exam: FittingExam) -> some View {
        let output = exam.takeLocation(forCode: code).flatMap {
            exam.transfers[$0.transferIndex].takes[$0.takeIndex].recordedOutput
        }
        return VStack(alignment: .leading, spacing: 4) {
            Text(code).font(.caption.monospaced().bold())
            if let output,
               let url = ReferenceAssetPaths.confinedURL(
                   relativePath: output.relativePath, in: projectFolder, requireExisting: true
               ) {
                if Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) {
                    GeneratedVideo(url: url)
                        .id("\(code):\(output.sha256):\(output.relativePath)")
                        .frame(width: 180, height: 120)
                } else {
                    PhotoView(url: url, fill: false)
                        .id("\(code):\(output.sha256):\(output.relativePath)")
                        .frame(width: 180, height: 120)
                }
            } else {
                Text("Output not attached")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    .frame(width: 180, height: 120)
                    .border(Color(nsColor: .separatorColor))
            }
            Button(output == nil ? "Attach output…" : "Replace output…") {
                attachOutput(forCode: code, in: exam)
            }
            .controlSize(.small)
            .disabled(exam.revealedAt != nil || mutating)
        }
    }

    private func reportSummary(_ report: FittingExam.TallyReport) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Tally (\(report.pairsChosen)/\(report.pairsPlanned) pairs)").font(.headline)
            Text(
                "Held-out: adapter on \(report.heldOut.preferredOn), off \(report.heldOut.preferredOff), "
                    + "neither \(report.heldOut.neither) (rejected on \(report.heldOut.rejectedOn), "
                    + "off \(report.heldOut.rejectedOff))"
            )
            .font(.callout.monospacedDigit())
            Text(
                "Trained (separate): adapter on \(report.trained.preferredOn), off \(report.trained.preferredOff), "
                    + "neither \(report.trained.neither) (rejected on \(report.trained.rejectedOn), "
                    + "off \(report.trained.rejectedOff))"
            )
            .font(.callout.monospacedDigit())
            Text(report.limits).font(.caption).foregroundStyle(StudioStyle.supportingText)
        }
    }
}

private extension FittingExamSheet {
    func reloadExams() {
        do {
            exams = try FittingExam.loadAll(in: projectFolder).filter { $0.runID == run.runID }
            if selectedID == nil { selectedID = exams.last?.id }
            syncSelection()
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func syncSelection() {
        guard let exam = selectedExam else {
            report = nil
            revealed = nil
            return
        }
        if exam.revealedAt != nil {
            revealed = try? exam.revealedPairs()
            report = try? exam.tally(in: projectFolder, requireComplete: false)
        } else {
            revealed = nil
            report = nil
        }
    }

    func attachOutput(forCode code: String, in exam: FittingExam) {
        guard !mutating, exam.revealedAt == nil else { return }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image, .movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        mutating = true
        errorMessage = nil
        statusMessage = nil
        Task {
            defer { mutating = false }
            do {
                let stateFile = try exam.storageDirectory(in: projectFolder)
                    .appendingPathComponent("exam-state.json")
                var updated = try FittingExam.load(from: stateFile)
                try await updated.importOutput(forCode: code, from: file, in: projectFolder)
                try updated.save(in: projectFolder)
                reloadExams()
                selectedID = updated.id
                statusMessage = "Recorded output for \(code)."
            } catch {
                errorMessage = StudioSession.describe(error)
            }
        }
    }

    func pick(pair: FittingExam.BlindPair, chosen: String?, in exam: FittingExam) {
        guard !mutating, exam.revealedAt == nil else { return }
        mutating = true
        errorMessage = nil
        defer { mutating = false }
        do {
            let stateFile = try exam.storageDirectory(in: projectFolder).appendingPathComponent("exam-state.json")
            var updated = try FittingExam.load(from: stateFile)
            try updated.recordChoice(left: pair.left, right: pair.right, chosen: chosen)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = updated.id
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func revealExam(_ exam: FittingExam) {
        guard !mutating else { return }
        mutating = true
        errorMessage = nil
        defer { mutating = false }
        do {
            let stateFile = try exam.storageDirectory(in: projectFolder).appendingPathComponent("exam-state.json")
            var updated = try FittingExam.load(from: stateFile)
            let result = try updated.reveal(in: projectFolder)
            try updated.save(in: projectFolder)
            reloadExams()
            selectedID = updated.id
            revealed = result.pairs
            report = result.report
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }
}
