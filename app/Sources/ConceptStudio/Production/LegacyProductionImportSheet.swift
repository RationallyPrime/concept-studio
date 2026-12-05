import AppKit
import SwiftUI

struct LegacyProductionImportSheet: View {
    @Bindable var session: StudioSession
    @Environment(\.dismiss) private var dismiss
    @State private var inventory: LegacyProductionImport?
    @State private var selection = LegacyProductionImport.Selection()
    @State private var working = false
    @State private var archive: URL?
    @State private var problems: [String] = []

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            StudioSection(
                title: "Copy adapter material",
                subtitle: "Choose what this production can use from an existing adapter folder."
            ) {
                if let production = session.production {
                    LabeledContent("Destination", value: production.directory.path)
                }
                HStack {
                    Button("Choose source folder…", systemImage: "folder") {
                        if let folder = ProjectAccess.chooseFolder(prompt: "Use adapter folder") { inspect(folder) }
                    }
                    if let inventory { Text(inventory.source.path).lineLimit(2).truncationMode(.middle) }
                }
            }
            if let inventory, archive == nil {
                Divider()
                Toggle("Planning scenes and plates (\(inventory.scenes.count) scenes)", isOn: $selection.planning)
                Toggle(
                    "Reference builds, pictures, cuts, audio and bundles (\(inventory.references.count) builds)",
                    isOn: $selection.references
                )
                .disabled(selection.planning)
                Toggle("Cockpit controls, latest receipt and all delivered outputs", isOn: $selection.cockpit)
                let chosen = inventory.selectedFiles(selection)
                let bytes = chosen.reduce(Int64.zero) { $0 + Int64($1.bytes) }
                let size = ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
                Text("\(chosen.count) source files · \(size). Editable copies use additional space.")
                    .foregroundStyle(.secondary)
                Text(
                    "Planning includes its references. Copied footage is available in the import folder."
                )
                .foregroundStyle(.secondary)
                problemList(inventory.warnings)
            }
            if let archive {
                StudioSection(title: "Copy complete") {
                    Text(
                        "The import contains the original files, including any unassigned footage, and its import map."
                    )
                    Button("Show imported material in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([archive.appendingPathComponent("original")])
                    }
                    problemList(problems)
                }
            }
            if working { ProgressView("Reading and checking files…").controlSize(.small) }
            HStack {
                if let production = session.production {
                    let folder = production.directory.appendingPathComponent("imports")
                    if FileManager.default.fileExists(atPath: folder.path) {
                        Button("Show past imports") { NSWorkspace.shared.open(folder) }
                    }
                }
                Spacer()
                Button(archive == nil ? "Cancel" : "Done") { dismiss() }.keyboardShortcut(.cancelAction)
                if let inventory, archive == nil {
                    Button("Copy selected material") { copy(inventory) }.buttonStyle(.borderedProminent)
                        .disabled(inventory.selectedFiles(selection).isEmpty)
                }
            }
        }
        .padding(24).frame(width: 590)
        .disabled(working).interactiveDismissDisabled(working)
        .onChange(of: selection.planning) { _, enabled in if enabled { selection.references = true } }
    }

    @ViewBuilder
    private func problemList(_ list: [String]) -> some View {
        if !list.isEmpty {
            ScrollView {
                VStack(alignment: .leading, spacing: 5) {
                    ForEach(Array(Set(list)).sorted(), id: \.self) { Text($0) }
                }.frame(maxWidth: .infinity, alignment: .leading)
            }.frame(maxHeight: 115)
        }
    }

    private func inspect(_ folder: URL) {
        guard let production = session.production else { return }
        let destination = production.directory
        working = true
        inventory = nil
        archive = nil
        Task {
            defer { working = false }
            do {
                inventory = try await Task.detached(priority: .userInitiated) {
                    try LegacyProductionImport.inspect(source: folder, destination: destination)
                }.value
            } catch { session.errorMessage = StudioSession.describe(error) }
        }
    }

    private func copy(_ inventory: LegacyProductionImport) {
        guard session.production?.id == inventory.productionID,
              session.production?.directory == inventory.destination, session.flushShots() else { return }
        let choices = selection
        working = session.perform("Copying adapter material…") {
            defer { working = false }
            let task = Task.detached(priority: .userInitiated) { try inventory.copy(choices) }
            let result = try await withTaskCancellationHandler { try await task.value } onCancel: { task.cancel() }
            guard session.production?.id == inventory.productionID,
                  session.production?.directory == inventory.destination, session.flushShots() else { return }
            session.production = try ProductionProject.open(at: inventory.destination)
            archive = result
            problems = try LegacyImportMap.read(in: result).problems
            session.message = "Selected adapter material copied."
        }
    }
}
