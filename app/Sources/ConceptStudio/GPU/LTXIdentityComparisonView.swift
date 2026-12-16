import AppKit
import ConceptCore
import PrevisCore
import SwiftUI
import UniformTypeIdentifiers

/// Read-and-plan sheet for matched held-out LTX-2.5 identity clip comparisons.
/// Displays the exact billable clip count before any scheduling, never starts paid
/// renders automatically, blinds treatments behind opaque codes until a human verdict
/// is saved, and keeps automated scores separate from the human decision.
struct LTXIdentityComparisonSheet: View {
    let run: TrainingRun
    let checkpointPath: String
    let defaultTrigger: String
    let projectFolder: URL
    @Environment(\.dismiss) private var dismiss

    @State private var trigger = ""
    @State private var promptWithTrigger = ""
    @State private var promptWithoutTrigger = ""
    @State private var seedText = "42, 117, 831"
    @State private var frames = LTXIdentityComparison.defaultFrames
    @State private var adapterStrength = 1.0
    @State private var includeNeutralBaseline = false
    @State private var heldOutFiles: [URL] = []
    @State private var comparisons: [LTXIdentityComparison] = []
    @State private var selectedID: UUID?
    @State private var seedChoices: [Int: LTXIdentityComparison.SeedChoice] = [:]
    @State private var overallDecision: LTXIdentityComparison.OverallDecision = .inconclusive
    @State private var verdictNotes = ""
    @State private var revealed: [LTXIdentityComparison.RevealedClip]?
    @State private var evidenceStatus: LTXIdentityComparison.EvidenceStatus = .inconclusive(reasons: [])
    @State private var resolvedClipURLs: [String: URL] = [:]
    @State private var mutating = false
    @State private var statusMessage: String?
    @State private var errorMessage: String?

    private static let frameChoices: [Int] = [49, 73, 97, 121, 145, 169, 193, 217, 241]
        .filter { ShotRenderModel.ltx25.isValid($0) && $0 <= ShotRenderModel.ltx25.maxFrames }

    private var parsedSeeds: [Int] {
        seedText
            .split(separator: ",")
            .compactMap { Int($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
            .filter { $0 >= 0 }
    }

    private var plannedControlCount: Int {
        includeNeutralBaseline ? 4 : 3
    }

    private var plannedBillableClips: Int {
        Set(parsedSeeds).count * plannedControlCount
    }

    private var selectedComparison: LTXIdentityComparison? {
        comparisons.first { $0.id == selectedID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Held-out LTX identity review").font(.title2.bold())
                    Text("\(run.runID) · \(checkpointPath)")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.cancelAction)
            }
            if let errorMessage { StudioNotice(errorMessage, symbol: "exclamationmark.triangle") }
            if let statusMessage {
                Text(statusMessage).font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    planSection
                    Divider()
                    savedReviewsSection
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(22)
        .frame(width: 760, height: 640)
        .instantPrintGround()
        .task {
            if trigger.isEmpty { trigger = defaultTrigger }
            reloadComparisons()
        }
    }

    private var planSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Plan matched comparison").font(.headline)
            Form {
                TextField("Concept trigger", text: $trigger)
                TextField("Held-out brief (with trigger)", text: $promptWithTrigger, axis: .vertical)
                    .lineLimit(2 ... 4)
                TextField("No-trigger bleed prompt (omit trigger)", text: $promptWithoutTrigger, axis: .vertical)
                    .lineLimit(2 ... 4)
                TextField("Matched seeds (comma separated)", text: $seedText)
                Picker("Clip length (24 fps)", selection: $frames) {
                    ForEach(Self.frameChoices, id: \.self) { count in
                        Text("\(count) frames").tag(count)
                    }
                }
                HStack {
                    Text("Adapter strength")
                    Slider(value: $adapterStrength, in: 0.2 ... 1.5, step: 0.05)
                    Text(String(format: "%.2f", adapterStrength)).monospacedDigit()
                }
                Toggle("Include no-trigger text baseline (4th control arm)", isOn: $includeNeutralBaseline)
            }.formStyle(.columns)
            HStack(spacing: 10) {
                Button("Add held-out reference photos…") { pickHeldOutFiles() }
                if !heldOutFiles.isEmpty {
                    Text("\(heldOutFiles.count) held-out file(s) selected")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    Button("Clear") { heldOutFiles = [] }
                }
            }
            Text(
                "\(plannedBillableClips) billable clips (\(Set(parsedSeeds).count) seeds × \(plannedControlCount) "
                    + "controls) will be frozen via the normal LTX clip path. No paid render starts automatically."
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
            Button("Freeze matched comparison plan") {
                Task { await freezePlan() }
            }
            .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
            .disabled(checkpointPath.isEmpty || heldOutFiles.isEmpty || parsedSeeds.isEmpty)
        }
    }

    @ViewBuilder private var savedReviewsSection: some View {
        Text("Saved blind reviews").font(.headline)
        if comparisons.isEmpty {
            Text("No saved LTX held-out comparison yet.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
        } else {
            Picker("Review", selection: $selectedID) {
                ForEach(comparisons.reversed()) { item in
                    Text(
                        "\(item.checkpointPath) · \(item.billableClipCount) clips · \(item.checkpointDigest.prefix(8))"
                    )
                    .tag(Optional(item.id))
                }
            }
            .onChange(of: selectedID) { loadSelectionState() }
            if let comparison = selectedComparison {
                reviewDetail(comparison)
            }
        }
    }

    private func reviewDetail(_ comparison: LTXIdentityComparison) -> some View {
        let sheet = comparison.blindSheet()
        let savedConclusiveInvalidated = comparison.humanVerdict.map {
            $0.decision != .inconclusive && !evidenceStatus.isComplete
        } ?? false
        return VStack(alignment: .leading, spacing: 10) {
            Text(comparison.billableSummary).font(.callout)
            Text("Checkpoint digest: \(comparison.checkpointDigest.prefix(16))…")
                .font(.caption.monospaced()).foregroundStyle(StudioStyle.supportingText)
            if savedConclusiveInvalidated {
                StudioNotice(
                    "Saved conclusive verdict was downgraded to Inconclusive because required clips "
                        + "or provenance are no longer complete and verified on disk.",
                    symbol: "exclamationmark.triangle"
                )
            }
            if !evidenceStatus.isComplete {
                StudioNotice(
                    "Inconclusive: " + evidenceStatus.reasons.joined(separator: " "),
                    symbol: "exclamationmark.triangle"
                )
            }
            ForEach(sheet.groups) { group in
                VStack(alignment: .leading, spacing: 6) {
                    Text("Seed \(group.seed)").font(.subheadline.bold())
                    HStack(spacing: 12) {
                        ForEach(group.entries) { entry in
                            blindClipCard(entry, comparison: comparison)
                        }
                    }
                    seedChoiceControls(group: group)
                        .disabled(comparison.revealedAt != nil || mutating)
                }
                .padding(.vertical, 4)
            }
            if !comparison.automatedScores.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Advisory automated scores (separate from your decision)").font(.caption.bold())
                    ForEach(comparison.automatedScores) { item in
                        Text("\(item.presentationCode) · \(item.metricName): \(String(format: "%.3f", item.score))")
                            .font(.caption.monospaced()).foregroundStyle(StudioStyle.supportingText)
                    }
                }
            }
            Text(
                "Human verdict applies only to these recorded clips and the frozen checkpoint; "
                    + "it does not certify unverified live renders."
            )
            .font(.caption).foregroundStyle(StudioStyle.supportingText)
            Picker("Human verdict", selection: $overallDecision) {
                ForEach(LTXIdentityComparison.OverallDecision.allCases, id: \.self) { choice in
                    Text(choice.rawValue).tag(choice)
                }
            }
            .disabled(comparison.revealedAt != nil || mutating)
            if !evidenceStatus.isComplete {
                Text("Conclusive verdicts and reveal require every blind clip to be recorded and verified.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
            TextField("Human review notes", text: $verdictNotes, axis: .vertical).lineLimit(2 ... 3)
                .disabled(comparison.revealedAt != nil || mutating)
            HStack(spacing: 12) {
                Button("Save human verdict") { saveVerdict(comparison) }
                    .disabled(comparison.revealedAt != nil || mutating)
                Button("Reveal treatments") { revealTreatments(comparison) }
                    .disabled(
                        comparison.humanVerdict == nil
                            || (!evidenceStatus.isComplete && comparison.revealedAt == nil)
                            || mutating
                    )
            }
            if let revealed {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Revealed treatments").font(.subheadline.bold())
                    ForEach(revealed) { clip in
                        Text("\(clip.presentationCode) · seed \(clip.seed) · \(clip.arm.label)")
                            .font(.caption.monospaced())
                    }
                }
            }
        }
    }

    private func blindClipCard(
        _ entry: LTXIdentityComparison.BlindEntry,
        comparison: LTXIdentityComparison
    ) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.presentationCode).font(.caption.monospaced().bold())
            if let url = resolvedClipURLs[entry.presentationCode], let recorded = entry.recordedOutput {
                GeneratedVideo(url: url)
                    .id("\(entry.presentationCode):\(recorded.sha256):\(recorded.relativePath)")
                    .frame(width: 200, height: 120)
            } else {
                Text("Not recorded yet")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    .frame(width: 200, height: 120)
                    .border(Color(nsColor: .separatorColor))
            }
            Button(entry.recordedOutput == nil ? "Attach clip…" : "Replace clip…") {
                attachClip(forCode: entry.presentationCode, in: comparison)
            }
            .controlSize(.small)
            .disabled(comparison.revealedAt != nil || mutating)
        }
    }

    private func seedChoiceControls(group: LTXIdentityComparison.BlindSeedGroup) -> some View {
        HStack(spacing: 8) {
            ForEach(group.entries) { entry in
                let active = seedChoices[group.seed] == .preferred(code: entry.presentationCode)
                Button(entry.presentationCode) {
                    seedChoices[group.seed] = .preferred(code: entry.presentationCode)
                }
                .buttonStyle(InkSegmentStyle(selected: active))
            }
            Button("Tie") { seedChoices[group.seed] = .tie }
                .buttonStyle(InkSegmentStyle(selected: seedChoices[group.seed] == .tie))
            Button("None") { seedChoices[group.seed] = .noneAcceptable }
                .buttonStyle(InkSegmentStyle(selected: seedChoices[group.seed] == .noneAcceptable))
        }
    }
}

private extension LTXIdentityComparisonSheet {
    func pickHeldOutFiles() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK {
            heldOutFiles = panel.urls
        }
    }

    func freezePlan() async {
        errorMessage = nil
        statusMessage = nil
        do {
            let spec = LTXIdentityComparison.PlanSpec(
                run: run,
                checkpointPath: checkpointPath,
                trigger: trigger,
                promptWithTrigger: promptWithTrigger,
                promptWithoutTrigger: promptWithoutTrigger,
                seeds: parsedSeeds,
                frames: frames,
                adapterStrength: adapterStrength,
                includeNeutralBaseline: includeNeutralBaseline,
                heldOutFiles: heldOutFiles,
                projectFolder: projectFolder
            )
            let planned = try await LTXIdentityComparison.planWithLocalProject(spec)
            try planned.save(in: projectFolder)
            reloadComparisons()
            selectedID = planned.id
            loadSelectionState()
            statusMessage = "Saved blind review plan (\(planned.billableClipCount) billable clips). "
                + "Nothing was submitted for rendering."
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func attachClip(forCode code: String, in comparison: LTXIdentityComparison) {
        guard !mutating, comparison.revealedAt == nil else { return }
        errorMessage = nil
        statusMessage = nil
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.allowedContentTypes = [.movie, .mpeg4Movie, .quickTimeMovie]
        guard panel.runModal() == .OK, let file = panel.url else { return }
        mutating = true
        let targetID = comparison.id
        Task {
            defer { mutating = false }
            do {
                let latestFile = try comparison.storageDirectory(in: projectFolder)
                    .appendingPathComponent("comparison.json")
                var updated = try LTXIdentityComparison.load(from: latestFile)
                try await updated.importOutput(forCode: code, from: file, in: projectFolder)
                try updated.save(in: projectFolder)
                reloadComparisons()
                selectedID = targetID
                statusMessage = "Recorded clip \(code) into blind review."
            } catch {
                errorMessage = StudioSession.describe(error)
            }
        }
    }

    func saveVerdict(_ comparison: LTXIdentityComparison) {
        guard !mutating, comparison.revealedAt == nil else { return }
        errorMessage = nil
        statusMessage = nil
        mutating = true
        defer { mutating = false }
        do {
            let latestFile = try comparison.storageDirectory(in: projectFolder)
                .appendingPathComponent("comparison.json")
            var updated = try LTXIdentityComparison.load(from: latestFile)
            let verdict = LTXIdentityComparison.HumanVerdict(
                seedChoices: seedChoices,
                decision: overallDecision,
                notes: verdictNotes
            )
            try updated.recordHumanVerdict(verdict, in: projectFolder)
            try updated.save(in: projectFolder)
            reloadComparisons()
            selectedID = updated.id
            statusMessage = evidenceStatus.isComplete
                ? "Human verdict saved. You can now reveal the treatments."
                : "Draft Inconclusive verdict saved. Attach remaining clips before revealing treatments."
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func revealTreatments(_ comparison: LTXIdentityComparison) {
        guard !mutating else { return }
        errorMessage = nil
        mutating = true
        defer { mutating = false }
        do {
            let latestFile = try comparison.storageDirectory(in: projectFolder)
                .appendingPathComponent("comparison.json")
            var updated = try LTXIdentityComparison.load(from: latestFile)
            let clips = try updated.reveal(in: projectFolder)
            try updated.save(in: projectFolder)
            reloadComparisons()
            selectedID = updated.id
            revealed = clips
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func reloadComparisons() {
        do {
            comparisons = try LTXIdentityComparison.loadAll(in: projectFolder)
                .filter { $0.runID == run.runID }
            if selectedID == nil { selectedID = comparisons.last?.id }
            loadSelectionState()
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func loadSelectionState() {
        guard let current = selectedComparison else {
            revealed = nil
            seedChoices = [:]
            overallDecision = .inconclusive
            verdictNotes = ""
            evidenceStatus = .inconclusive(reasons: [])
            resolvedClipURLs = [:]
            return
        }
        let status = current.evidenceStatus(in: projectFolder)
        evidenceStatus = status
        var urls: [String: URL] = [:]
        for clip in current.clips {
            if let recorded = clip.recordedOutput,
               let url = ReferenceAssetPaths.confinedURL(
                   relativePath: recorded.relativePath, in: projectFolder, requireExisting: true
               ) {
                urls[clip.presentationCode] = url
            }
        }
        resolvedClipURLs = urls
        let effective = current.validatedHumanVerdict(given: status)
        seedChoices = effective?.seedChoices ?? [:]
        overallDecision = effective?.decision ?? .inconclusive
        verdictNotes = effective?.notes ?? ""
        revealed = current.revealedAt != nil ? (try? current.revealedClips()) : nil
    }
}
