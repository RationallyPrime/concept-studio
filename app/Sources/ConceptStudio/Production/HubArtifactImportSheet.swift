import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct HubArtifactImportSheet: View {
    /// A repository to open at once, and where its adapter goes.
    struct Start {
        let repo: String
        var asset: UUID?
        var name = ""
    }

    let session: StudioSession
    let project: ProductionProject
    var start: Start?
    let transport: any HTTPTransport
    /// The asset, and the adapter that was picked. A RefPack has none.
    let onImport: (ProductionAsset, HubImportedAdapter?) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(\.stillWorkerLoadsAdapters) private var loadsAdapters
    @State private var link = ""
    @State private var kind = HubArtifactImport.Kind.adapter
    @State private var catalog: HubArtifactImport.Catalog?
    @State private var path: String?
    @State private var prepared: HubArtifactImport?
    @State private var destination: UUID?
    @State private var name = ""
    @State private var role = ReferenceAssetRole.character
    @State private var variant: HubAdapterVariant?
    @State private var trigger = ""
    @State private var useSuggestion = false
    @State private var task: Task<Void, Never>?
    @State private var progress = ""
    @State private var error = ""

    init(
        session: StudioSession, project: ProductionProject, start: Start? = nil,
        transport: any HTTPTransport = URLSessionTransport(),
        onImport: @escaping (ProductionAsset, HubImportedAdapter?) -> Void
    ) {
        self.session = session
        self.project = project
        self.start = start
        self.transport = transport
        self.onImport = onImport
        _link = State(initialValue: start?.repo ?? "")
        _destination = State(initialValue: start?.asset)
    }

    private var existing: ProductionAsset? {
        project.assets.first { $0.id == destination }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Import from Hugging Face").font(.title2.bold())
                .accessibilityAddTraits(.isHeader)
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    TextField("Repository or file link", text: $link)
                        .textFieldStyle(.roundedBorder).onSubmit(load)
                    Button("Find files", action: load).disabled(link.trimmingCharacters(in: .whitespaces).isEmpty)
                }
                Picker("Import as", selection: $kind) {
                    ForEach(HubArtifactImport.Kind.allCases) { Text($0.rawValue).tag($0) }
                }.pickerStyle(.segmented)
                if let catalog { fileSelection(catalog) }
                if let prepared { details(prepared) }
            }.disabled(task != nil)
            if !error.isEmpty { StudioNotice(error, symbol: "exclamationmark.triangle") }
            if task != nil { ProgressView(progress).controlSize(.small) }
            HStack {
                Spacer()
                if task != nil {
                    Button("Cancel") { task?.cancel() }.keyboardShortcut(.cancelAction)
                } else {
                    Button("Close") { dismiss() }.keyboardShortcut(.cancelAction)
                }
                Button("Import", action: install)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(task != nil || !ready)
            }
        }
        .padding(24).frame(width: 580)
        .interactiveDismissDisabled(task != nil)
        .onChange(of: link) { _, _ in resetCatalog() }
        .onChange(of: kind) { _, _ in chooseFirst() }
        .onChange(of: path) { _, _ in clearPrepared() }
        .onChange(of: destination) { _, _ in useSuggestion = false }
        .onAppear { if start != nil, catalog == nil { load() } }
        .onDisappear { clearPrepared() }
    }

    private var ready: Bool {
        guard let prepared,
              destination != nil || !name.trimmingCharacters(in: .whitespaces).isEmpty else { return false }
        if case .adapter = prepared.payload { return variant != nil }
        return true
    }

    @ViewBuilder private func fileSelection(_ catalog: HubArtifactImport.Catalog) -> some View {
        let files = catalog.choices(for: kind)
        if files.isEmpty {
            StudioNotice("No matching files in this revision.")
        } else {
            HStack {
                Picker("File", selection: $path) {
                    Text("Choose a file").tag(nil as String?)
                    ForEach(files, id: \.self) { Text($0).tag(Optional($0)) }
                }
                Button("Inspect file", action: prepare).disabled(path == nil)
            }
            Text("\(catalog.location.repo.id) · \(catalog.commit.prefix(12))")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder private func details(_ item: HubArtifactImport) -> some View {
        Picker("Asset", selection: $destination) {
            Text("Create new asset").tag(nil as UUID?)
            ForEach(project.assets) { Text($0.title).tag(Optional($0.id)) }
        }
        if existing == nil {
            TextField("Asset name", text: $name).textFieldStyle(.roundedBorder)
            Picker("Role", selection: $role) {
                ForEach(ReferenceAssetRole.allCases) { Text($0.displayName).tag($0) }
            }
        }
        switch item.payload {
        case let .adapter(_, detected, _):
            let choices = HubAdapterVariant.choices(for: item.adapterModel)
            if detected == nil {
                Text(
                    item.adapterModel == .ltx25
                        ? "The weights match LTX-2.5 (22B), but the file has no version metadata. "
                        + "Confirm it is an LTX-2.5 identity adapter (not LTX-2.3 or an IC-LoRA) before importing."
                        : "The weights alone can’t identify the training checkpoint. "
                        + "Check the training settings before confirming an H3 video checkpoint."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            Picker("Trained for", selection: $variant) {
                Text("Unknown").tag(nil as HubAdapterVariant?)
                ForEach(choices) { Text($0.displayLabel).tag(Optional($0)) }
            }.disabled(detected != nil)
            if let limit = item.adapterModel?.limit(loadsAdapters: loadsAdapters) { StudioNotice(limit) }
            TextField("Trigger phrase (optional)", text: $trigger).textFieldStyle(.roundedBorder)
        case let .refPack(pack):
            if !pack.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Text(pack.description).font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .lineLimit(6)
                if let existing, !existing.description.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Toggle("Use the suggested text for this asset", isOn: $useSuggestion)
                }
            }
        }
    }

    private func load() {
        let input = link
        let client = session.hubClient(transport: transport)
        resetCatalog()
        run("Finding files…") {
            catalog = try await HubArtifactImport.catalog(input, client: client)
            chooseFirst()
        }
    }

    private func prepare() {
        guard let catalog, let path else { return }
        let client = session.hubClient(transport: transport)
        let type = kind
        clearPrepared()
        run("Downloading and checking files…") {
            let result = try await HubArtifactImport.prepare(path: path, kind: type, catalog: catalog, client: client)
            prepared = result
            name = start.map(\.name).flatMap { $0.isEmpty ? nil : $0 } ?? result.name
            switch result.payload {
            case let .adapter(_, detected, suggestedTrigger):
                variant = detected
                trigger = suggestedTrigger
                role = .character
            case let .refPack(pack):
                role = pack.role
            }
        }
    }

    private func install() {
        guard let prepared, let current = session.production, current.id == project.id else { return }
        let selection = destination
        let title = name
        let chosenRole = role
        let chosenVariant = variant
        let chosenTrigger = trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        let useText = useSuggestion
        run("Saving in Cast & World…") {
            let write = Task.detached(priority: .userInitiated) {
                var updated = try ProductionProject.open(at: current.directory)
                guard updated.id == current.id else { throw StudioError.message("The project folder changed.") }
                let asset = try updated.importHubArtifact(
                    prepared, into: selection, name: title, role: chosenRole, variant: chosenVariant,
                    trigger: chosenTrigger, useSuggestedDescription: useText
                )
                return (updated, asset)
            }
            let (updated, asset) = try await withTaskCancellationHandler {
                try await write.value
            } onCancel: { write.cancel() }
            if session.production?.id == updated.id {
                session.production = updated
                onImport(asset, prepared.adapter(in: asset))
            }
            dismiss()
        }
    }

    private func run(_ label: String, action: @escaping @MainActor () async throws -> Void) {
        guard task == nil else { return }
        error = ""
        progress = label
        task = Task { @MainActor in
            defer { task = nil }
            do {
                try await action()
            } catch where Task.isCancelled {
                return
            } catch HubError.http(status: 401, body: _), HubError.http(status: 403, body: _) {
                error = "Sign in to Hugging Face with access to this repository, then try again."
            } catch {
                self.error = StudioSession.describe(error)
            }
        }
    }

    private func resetCatalog() {
        catalog = nil
        path = nil
        clearPrepared()
        error = ""
    }

    private func chooseFirst() {
        clearPrepared()
        let choices = catalog?.choices(for: kind) ?? []
        if let catalog, let file = catalog.location.file, choices.contains(file) {
            path = file
        } else {
            path = choices.count == 1 ? choices.first : start == nil ? nil : catalog?.newestAdapter
        }
    }

    private func clearPrepared() {
        prepared?.removeTemporaryFiles()
        prepared = nil
        useSuggestion = false
    }
}
