import SwiftUI

extension ProjectTrainingRecord {
    /// A retrieval or publication can update an older run after a new run starts.
    var latestAdapterResult: TrainingResult? {
        guard let latest = runs.max(by: { $0.startedAt < $1.startedAt }) else { return results.last }
        return results.last { $0.runID == latest.runID } ?? latest.result
    }
}

extension AdapterLibrary {
    func trainingRecord(for id: UUID) throws -> ProjectTrainingRecord {
        let folder = try resolve(id)
        let access = folder.startAccessingSecurityScopedResource()
        defer { if access { folder.stopAccessingSecurityScopedResource() } }
        return ProjectTrainingRecord.load(from: folder)
    }

    func isInProgress(_ entry: Entry) -> Bool {
        switch try? trainingRecord(for: entry.id).latestAdapterResult?.state {
        case .pushed, .saved: false
        default: true
        }
    }
}

struct AdapterProgressLinks<Row: View>: View {
    @Bindable var session: StudioSession
    @ViewBuilder var row: (AdapterLibrary.Entry) -> Row
    @State private var unfinished: Set<UUID> = []

    var body: some View {
        let entries = session.adapterLibrary.entries
        VStack(alignment: .leading, spacing: 4) {
            ForEach(entries.filter { unfinished.contains($0.id) || $0.id == session.adapterID }) { entry in
                row(entry)
            }
        }
        .task(id: entries.map(\.id)) { refresh() }
        .onChange(of: session.workspace) { refresh() }
        .onChange(of: session.gpu.result) { refresh() }
    }

    private func refresh() {
        unfinished = Set(session.adapterLibrary.entries.filter(session.adapterLibrary.isInProgress).map(\.id))
    }
}

struct AdapterLibraryView: View {
    @Bindable var session: StudioSession

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                Button("Add adapter folder…", systemImage: "folder.badge.plus") {
                    guard let directory = ProjectAccess.chooseFolder(prompt: "Add adapter") else { return }
                    do {
                        try session.adapterLibrary.register(directory)
                    } catch { session.errorMessage = StudioSession.describe(error) }
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
                if session.adapterLibrary.entries.isEmpty {
                    StudioNotice("Add a folder containing job.yaml, or train an adapter to start a new one.")
                } else {
                    ForEach(session.adapterLibrary.entries) { entry in
                        AdapterLibraryDetail(session: session, entry: entry)
                        Divider()
                    }
                }
            }
            .padding(24).frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct AdapterLibraryDetail: View {
    @Bindable var session: StudioSession
    let entry: AdapterLibrary.Entry
    @State private var results: [TrainingResult] = []
    @State private var accessible = true

    var body: some View {
        HStack(alignment: .top) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.name).font(.headline)
                Text("Resume at \(entry.lastStep.title)").foregroundStyle(.secondary)
                if !accessible {
                    Label(
                        "Folder unavailable. Choose the adapter folder to reconnect it.",
                        systemImage: "exclamationmark.triangle"
                    )
                } else if results.isEmpty {
                    Text("No training results yet.").font(.callout).foregroundStyle(.secondary)
                } else {
                    ForEach(results, id: \.runID) { result in
                        Text("\(result.runID) · \(result.summary)").font(.callout).textSelection(.enabled)
                    }
                }
            }
            Spacer()
            Button(accessible ? "Open training journey" : "Reconnect folder…") { session.openAdapter(entry.id) }
        }
        .task(id: entry.id) { load() }
    }

    private func load() {
        do {
            let record = try session.adapterLibrary.trainingRecord(for: entry.id)
            results = record.results
            accessible = true
        } catch { accessible = false }
    }
}
