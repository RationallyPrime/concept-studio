import Foundation
import ShotsMedia
import SwiftUI

/// A finished training run, on its way into a film's Cast & World.
struct TrainedModel: Identifiable {
    enum Place: Equatable {
        /// Published to this Hugging Face repository.
        case hub(String)
        /// Saved in the adapter project on this Mac.
        case mac
    }

    let adapter: UUID
    let runID: String
    let place: Place
    let model: AdapterModel
    /// What the new character is called unless the user changes it.
    var name = ""

    var id: String {
        runID
    }

    /// Nil for a run without a delivered model, and for models a film can't use.
    init?(run: TrainingRun, state: TrainingResult.State?, adapter: UUID) {
        guard let model = run.adapterModel else { return nil }
        // A copy on this Mac needs no download.
        if run.localSavedFolder != nil {
            place = .mac
        } else if case let .pushed(repo) = state {
            place = .hub(repo)
        } else { return nil }
        self.adapter = adapter
        self.model = model
        runID = run.runID
    }

    /// Published runs of one model with no copy on this Mac, newest first.
    static func published(in folder: URL, adapter: UUID, model: AdapterModel) -> [Self] {
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        let models = ProjectTrainingRecord.load(from: folder).runs.sorted { $0.startedAt > $1.startedAt }
            .compactMap { Self(run: $0, state: $0.result?.state, adapter: adapter) }
            .filter { $0.model == model && $0.place != .mac }
        // Runs can share a repository, and the import sheet lists all of its files.
        return models.enumerated().filter { index, item in
            !models[..<index].contains { $0.place == item.place }
        }.map(\.element)
    }
}

extension ShotPlan {
    /// The final checkpoint of the latest run that has one on this Mac.
    static func newestCheckpoint(in adapter: URL, choices: [String: [String]]) -> (run: String, path: String)? {
        let access = adapter.startAccessingSecurityScopedResource()
        defer { if access { adapter.stopAccessingSecurityScopedResource() } }
        let runs = ProjectTrainingRecord.load(from: adapter).runs.filter { choices[$0.runID] != nil }
        guard let run = runs.max(by: { $0.startedAt < $1.startedAt }),
              let paths = choices[run.runID] else { return nil }
        if let saved = run.retrievedCheckpoint?.path, paths.contains(saved) { return (run.runID, saved) }
        return RunArtifacts.newest(paths.map { RunFile(path: $0, size: 0, sha256: "") }).map { (run.runID, $0.path) }
    }
}

extension HubArtifactImport.Catalog {
    /// The final adapter in the repository, or its latest step.
    var newestAdapter: String? {
        RunArtifacts.newest(choices(for: .adapter).map { RunFile(path: $0, size: 0, sha256: "") })?.path
    }
}

extension StudioSession {
    /// The run on screen, if the open film can use it.
    var trainedModel: TrainedModel? {
        guard production != nil, let adapterID, let run = gpu.monitoredRun,
              var trained = TrainedModel(run: run, state: gpu.monitoredResultState, adapter: adapterID)
        else { return nil }
        trained.name = (try? adapterLibrary.triggers(for: adapterID))?.first ?? ""
        return trained
    }

    func showInCast(_ asset: ProductionAsset) {
        castSelection = asset.id
        selectCast()
    }
}

/// The step after training: puts the finished model on a character in the open film, if Studio can render with it.
struct UseTrainedModelButton: View {
    let session: StudioSession
    @Environment(\.stillWorkerLoadsAdapters) private var loadsAdapters
    @State private var using: TrainedModel?

    var body: some View {
        if let project = session.production, let trained = session.trainedModel {
            if let limit = trained.model.limit(loadsAdapters: loadsAdapters) {
                Text(limit).font(.callout).foregroundStyle(StudioStyle.supportingText)
            } else { offer(trained, in: project) }
        }
    }

    private func offer(_ trained: TrainedModel, in project: ProductionProject) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Button("Use in \(project.name)…", systemImage: "film") { using = trained }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .disabled(!project.isWritable)
            Text("Adds it to a character in Cast & World, for \(trained.model.use).")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
        .sheet(item: $using) { trained in
            let linked = project.assets.first { $0.adapterID == trained.adapter }?.id
            if case let .hub(repo) = trained.place {
                HubArtifactImportSheet(
                    session: session, project: project,
                    start: .init(repo: repo, asset: linked, name: trained.name)
                ) { asset, _ in session.showInCast(asset) }
            } else {
                LinkTrainedModelSheet(session: session, project: project, trained: trained, destination: linked)
            }
        }
    }
}

/// A model that is only on this Mac stays in its adapter project. The character is linked to it.
struct LinkTrainedModelSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let trained: TrainedModel
    @State var destination: UUID?
    @State private var name = ""
    @State private var problem = ""
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Use in \(project.name)").font(.title2.bold()).accessibilityAddTraits(.isHeader)
            Picker("Asset", selection: $destination) {
                Text("Create new character").tag(nil as UUID?)
                ForEach(project.assets) { Text($0.title).tag(Optional($0.id)) }
            }
            if destination == nil { TextField("Name", text: $name).textFieldStyle(.roundedBorder) }
            if !problem.isEmpty { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Use model", action: link).keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(destination == nil && name.trimmingCharacters(in: .whitespaces).isEmpty)
            }
        }
        .padding(24).frame(width: 440)
        .onAppear { name = trained.name }
    }

    private func link() {
        guard var current = session.production, current.id == project.id else { return }
        do {
            let asset = try current.link(trained.adapter, to: destination, named: name)
            session.production = current
            dismiss()
            session.showInCast(asset)
        } catch { problem = StudioSession.describe(error) }
    }
}

extension ProductionProject {
    /// Links a trained adapter to an asset, or to a new character.
    mutating func link(_ adapter: UUID, to id: UUID?, named name: String) throws -> ProductionAsset {
        var asset: ProductionAsset
        if let id {
            guard let existing = assets.first(where: { $0.id == id }) else {
                throw StudioError.message("The selected Cast & World asset is no longer in this project.")
            }
            asset = existing
        } else {
            asset = newAsset(name: name.trimmingCharacters(in: .whitespacesAndNewlines), role: .character)
        }
        asset.adapterID = adapter
        try storeAsset(asset)
        return asset
    }
}
