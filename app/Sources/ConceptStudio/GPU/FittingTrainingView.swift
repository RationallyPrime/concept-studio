import AppKit
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

struct FittingTrainingView: View {
    let session: StudioSession
    let workspace: GPUWorkspace
    struct ExamTarget: Identifiable {
        var id: String {
            run.runID
        }

        let run: TrainingRun
        let checkpoint: String
    }

    static func examTargets(
        runs: [TrainingRun], selectedRunID: String, savedExams: [FittingExam]
    ) -> [ExamTarget] {
        let savedByRun = Dictionary(grouping: savedExams, by: \.runID)
        let eligible = runs.compactMap { run -> ExamTarget? in
            guard run.isFitting else { return nil }
            if let checkpoint = run.retrievedCheckpoint?.path {
                return ExamTarget(run: run, checkpoint: checkpoint)
            }
            if let existing = savedByRun[run.runID]?.last {
                return ExamTarget(run: run, checkpoint: existing.checkpointPath)
            }
            return nil
        }
        var ordered = Array(eligible.reversed())
        if let index = ordered.firstIndex(where: { $0.run.runID == selectedRunID }), index > 0 {
            ordered.insert(ordered.remove(at: index), at: 0)
        }
        return ordered
    }

    private var availableExamTargets: [ExamTarget] {
        let saved = workspace.projectFolder.flatMap { try? FittingExam.loadAll(in: $0) } ?? []
        return Self.examTargets(
            runs: workspace.runHistory, selectedRunID: workspace.selectedHistoryRunID, savedExams: saved
        )
    }

    @State private var editing: ReferenceAssetRole?
    @State private var examTarget: ExamTarget?
    @State private var set: FittingDataset?
    @State private var problem: String?

    var body: some View {
        StudioSection(title: "Train an outfit change or prop action", subtitle: "H3 Ref2VA · paired photographs") {
            if let digest = workspace.fittingDigest {
                Text("Only these pictures and their saved captions go to the training GPU. "
                    + "The set stays in this project even when you use a different dataset.")
                    .fixedSize(horizontal: false, vertical: true)
                if let set, set.digest == digest {
                    ForEach(set.rows.indices, id: \.self) { index in
                        let row = set.rows[index]
                        HStack(alignment: .top) {
                            FittingPhoto(title: "Person · Picture 1", url: row.person)
                            FittingPhoto(title: row.role.displayName + " · Picture 2", url: row.reference)
                            FittingPhoto(title: "Result · Target", url: row.target)
                        }
                        Text(row.caption).font(.callout).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                        Divider()
                    }
                } else if let problem { StudioNotice(problem) } else { ProgressView() }
                if let issue = workspace.fittingTrainingIssue { StudioNotice(issue) }
                Button("Use the ordinary project dataset") {
                    session.useCurrentTrainingDataset()
                }
            } else {
                Text("Pair a person with an outfit or a prop and a separate result. "
                    + "Each result teaches the same transformation.")
                    .fixedSize(horizontal: false, vertical: true)
            }
            if workspace.isH3Training {
                Menu("Pair photographs…") {
                    Button("Outfit change") { editing = .outfit }
                    Button("Prop action") { editing = .item }
                }
                .disabled(workspace.nativeRecipe != nil || workspace.initialCheckpoint != nil)
                if workspace.nativeRecipe != nil || workspace.initialCheckpoint != nil {
                    Text("Choose the standard H3 recipe for paired training.").foregroundStyle(.secondary)
                }
            }
            let targets = availableExamTargets
            if targets.count == 1, let only = targets.first, workspace.projectFolder != nil {
                Button("Blind exam on unseen pairs…") { examTarget = only }
            } else if targets.count > 1, workspace.projectFolder != nil {
                Menu("Blind exam on unseen pairs…") {
                    ForEach(targets) { target in
                        Button("\(target.run.runID) · \((target.checkpoint as NSString).lastPathComponent)") {
                            examTarget = target
                        }
                    }
                }
            }
        }
        .disabled(workspace.isBusy || workspace.isTraining || session.busy || session.editing)
        .sheet(item: $editing) { role in FittingEditor(session: session, workspace: workspace, role: role) }
        .sheet(item: $examTarget) { target in
            if let folder = workspace.projectFolder {
                FittingExamSheet(
                    session: session,
                    run: target.run,
                    checkpointPath: target.checkpoint,
                    projectFolder: folder
                )
            }
        }
        .task(id: workspace.fittingDigest) {
            problem = nil
            set = nil
            guard let folder = workspace.projectFolder, let digest = workspace.fittingDigest else { return }
            do {
                let result = try await Task.detached { try FittingDataset.load(in: folder, digest: digest) }.value
                if !Task.isCancelled { set = result }
            } catch { if !Task.isCancelled { problem = error.localizedDescription } }
        }
    }
}

private struct FittingPhoto: View {
    let title: String
    let url: URL?

    var body: some View {
        VStack(spacing: 6) {
            Group {
                if let url {
                    PhotoView(url: url, fill: false).id(url)
                } else {
                    Image(systemName: "photo").font(.title).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity).frame(height: 150)
            Text(title).font(.callout.bold())
        }.frame(maxWidth: .infinity)
    }
}

private struct FittingEditor: View {
    let session: StudioSession
    let workspace: GPUWorkspace
    let role: ReferenceAssetRole
    @Environment(\.dismiss) private var dismiss
    @State private var examples = [FittingExample()]
    @State private var problem: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text(role == .item ? "Pair a person and a prop" : "Pair the fitting photographs").font(.title2.bold())
            if role == .item {
                Text("Choose a separate result for each pair. Describe what the person (<Subject 1>) "
                    + "does with the prop (<Subject 2>). Use both tags in your action.")
            } else {
                Text("Use neutral clothing for the person and a different wearer for the outfit. "
                    + "Check that the result shows the first person wearing that exact outfit.")
            }
            ScrollView {
                ForEach($examples) { $example in
                    HStack(alignment: .top, spacing: 12) {
                        control("Person · Picture 1", role: .character, selection: $example.person)
                        control(role.displayName + " · Picture 2", role: role, selection: $example.reference)
                        VStack {
                            FittingPhoto(title: "Result · Target", url: example.target)
                            Button("Choose result…") {
                                if let url = chooseFile() { example.target = url }
                            }
                        }
                    }
                    HStack {
                        TextField(
                            role == .item ? "Action in the result" : "Optional action or setting in the result",
                            text: $example.detail
                        )
                        if examples.count > 1 {
                            Button("Remove pair") { examples.removeAll { $0.id == example.id } }
                        }
                    }
                    Divider()
                }
            }
            Button("Add another pair") { examples.append(FittingExample()) }
            Text("Saving selects pruned Ref2VA, batch 1, without augmentation, regularization or a training adapter. "
                + "Review the captions on Training before starting the GPU job.")
                .font(.callout).foregroundStyle(.secondary)
            if let problem { StudioNotice(problem) }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button(saving ? "Checking…" : "Save and review") { save() }
                    .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 760, height: 590)
        .disabled(saving).interactiveDismissDisabled(saving)
    }

    private func control(
        _ label: String, role: ReferenceAssetRole, selection: Binding<FittingExample.Picture?>
    ) -> some View {
        VStack {
            FittingPhoto(title: label, url: selection.wrappedValue?.url)
            Menu(selection.wrappedValue?.asset?.name ?? "Choose reference…") {
                Button("Choose file…") {
                    if let url = chooseFile() { selection.wrappedValue = .init(url: url) }
                }
                if let production = session.production {
                    ForEach(production.assets.filter { $0.role == role }) { asset in
                        ForEach(asset.pictures) { picture in
                            Button("\(asset.title) · \(picture.name)") {
                                do {
                                    selection.wrappedValue = try .init(
                                        url: picture.source(in: production.directory), asset: asset
                                    )
                                } catch { problem = error.localizedDescription }
                            }
                        }
                    }
                }
            }
        }
    }

    private func chooseFile() -> URL? {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.png, .jpeg, .webP]
        return panel.runModal() == .OK ? panel.url : nil
    }

    private func save() {
        guard let folder = workspace.projectFolder else { return }
        let inputs = examples, triggers = workspace.triggerList, selected = role
        saving = true
        Task {
            defer { saving = false }
            do {
                let result = try await Task.detached {
                    try FittingDataset.save(inputs, in: folder, triggers: triggers, role: selected)
                }.value
                guard folder == workspace.projectFolder else { throw CancellationError() }
                try workspace.chooseFitting(result)
                dismiss()
            } catch { problem = error.localizedDescription }
        }
    }
}
