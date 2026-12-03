import AppKit
import ShotsMedia
import SwiftUI

struct ReferenceImportSheet: View {
    let project: URL
    let destination: [ReferenceLibraryEntry]
    let onImport: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var sourceProject: URL?
    @State private var assets: [ReferenceLibraryEntry] = []
    @State private var loading = false
    @State private var sourceRevision = 0
    @State private var selectedSlug: String?
    @State private var copyName = ""
    @State private var importing = false
    @State private var errorText = ""

    private var selected: ReferenceLibraryEntry? {
        assets.first { $0.id == selectedSlug }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from another project").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            HStack {
                Button("Choose Project Folder…", systemImage: "folder") { chooseProject() }
                if let sourceProject { Text(sourceProject.lastPathComponent) }
            }
            if loading {
                ProgressView("Loading references…").controlSize(.small)
            } else if assets.isEmpty, sourceProject != nil {
                StudioNotice("This folder contains no built references.")
            } else if !assets.isEmpty {
                List(assets, selection: $selectedSlug) { entry in
                    let asset = entry.asset
                    HStack {
                        if let preview = entry.previewURL {
                            PhotoView(url: preview, fill: true).frame(width: 42, height: 42).clipped()
                        }
                        Text(asset.name)
                        Text(asset.role.displayName).foregroundStyle(.secondary)
                        Spacer()
                        Text(asset.slug).foregroundStyle(.secondary)
                    }.tag(asset.slug)
                }
            }
            if let selected, let existing = destination.first(where: {
                $0.id.caseInsensitiveCompare(selected.id) == .orderedSame
            }) {
                collisionOptions(for: selected, existing: existing)
            } else if let selected {
                Button("Import Reference") { importBuild(selected.asset, as: selected.id) }
                    .buttonStyle(.borderedProminent)
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            if importing { ProgressView("Copying and checking artifacts…").controlSize(.small) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(importing)
            }
        }
        .task(id: sourceRevision) { await loadSourceProject() }
        .onChange(of: selectedSlug) { _, _ in
            copyName = selected.map { availableSlug(for: $0.asset.name) } ?? ""
            errorText = ""
        }
        .padding(24).frame(width: 600, height: 420).disabled(importing)
        .interactiveDismissDisabled(importing)
    }

    private func collisionOptions(for source: ReferenceLibraryEntry, existing: ReferenceLibraryEntry) -> some View {
        let asset = source.asset
        let newer = ProjectReferenceLibrary.canUpdate(existing.asset, from: asset)
        let canRestore = ProjectReferenceLibrary.sameBuild(existing.asset, as: asset)
            && existing.rebuildRequest == nil && source.rebuildRequest != nil
        let explanation = if newer {
            "Updating keeps the slug and uses this newer build in existing Shots bindings."
        } else if canRestore {
            "The source project now has media for this build. Import it to enable rebuilding."
        } else {
            "This project already has this build or a newer one."
        }
        return VStack(alignment: .leading, spacing: 8) {
            Text(explanation).foregroundStyle(StudioStyle.supportingText)
            HStack {
                Button(canRestore ? "Import Source Media" : "Update Existing") { importBuild(asset, as: existing.id) }
                    .disabled(!newer && !canRestore)
                Spacer()
                TextField("New slug", text: $copyName).textFieldStyle(.roundedBorder)
                Button("Import as Separate Copy") {
                    let slug = availableSlug(for: copyName)
                    importBuild(asset, as: slug)
                }
                .disabled(copyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func availableSlug(for name: String) -> String {
        ProjectReferenceLibrary.uniqueSlug(for: name, in: project, occupiedSlugs: destination.map(\.id))
    }

    private func loadSourceProject() async {
        guard let sourceProject else { return }
        let entries = await Task.detached(priority: .userInitiated) {
            let accessed = sourceProject.startAccessingSecurityScopedResource()
            defer { if accessed { sourceProject.stopAccessingSecurityScopedResource() } }
            return ProjectReferenceLibrary.records(in: sourceProject).map {
                ReferenceLibraryEntry(asset: $0, in: sourceProject)
            }
        }.value
        guard !Task.isCancelled else { return }
        assets = entries
        selectedSlug = entries.first?.id
        loading = false
    }

    private func chooseProject() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        errorText = ""
        guard folder.resolvingSymlinksInPath() != project.resolvingSymlinksInPath() else {
            errorText = "Choose a different project folder."
            return
        }
        sourceProject = folder
        assets = []
        selectedSlug = nil
        loading = true
        sourceRevision += 1
    }

    private func importBuild(_ asset: ReferenceAssetRecord, as slug: String) {
        guard let sourceProject else { return }
        importing = true
        errorText = ""
        Task {
            defer { importing = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let accessed = sourceProject.startAccessingSecurityScopedResource()
                    defer { if accessed { sourceProject.stopAccessingSecurityScopedResource() } }
                    try ProjectReferenceLibrary.importBuild(asset, from: sourceProject, as: slug, into: project)
                }.value
                onImport()
                dismiss()
            } catch {
                errorText = StudioSession.describe(error)
            }
        }
    }
}
