import AppKit
import ShotsMedia
import SwiftUI

struct ReferenceImportSheet: View {
    let project: URL
    let onImport: () -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var sourceProject: URL?
    @State private var assets: [ReferenceAssetRecord] = []
    @State private var selectedSlug: String?
    @State private var copyName = ""
    @State private var importing = false
    @State private var errorText = ""

    private var selected: ReferenceAssetRecord? {
        assets.first { $0.slug == selectedSlug }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Import from another project").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            HStack {
                Button("Choose Project Folder…", systemImage: "folder") { chooseProject() }
                if let sourceProject { Text(sourceProject.lastPathComponent) }
            }
            if assets.isEmpty, sourceProject != nil {
                StudioNotice("This folder contains no built references.")
            } else if !assets.isEmpty {
                List(assets, selection: $selectedSlug) { asset in
                    HStack {
                        if let preview = asset.previewURL {
                            PhotoView(url: preview, fill: true).frame(width: 42, height: 42).clipped()
                        }
                        Text(asset.name)
                        Text(asset.role.displayName).foregroundStyle(.secondary)
                        Spacer()
                        Text(asset.slug).foregroundStyle(.secondary)
                    }.tag(asset.slug)
                }
            }
            if let selected, let existing = ProjectReferenceLibrary.records(in: project).first(where: {
                $0.slug.caseInsensitiveCompare(selected.slug) == .orderedSame
            }) {
                collisionOptions(for: selected, existing: existing)
            } else if let selected {
                Button("Import Reference") { importBuild(selected, as: selected.slug) }
                    .buttonStyle(.borderedProminent)
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            if importing { ProgressView("Copying and checking artifacts…").controlSize(.small) }
            HStack {
                Spacer()
                Button("Close") { dismiss() }.keyboardShortcut(.cancelAction).disabled(importing)
            }
        }
        .onChange(of: selectedSlug) { _, _ in
            copyName = selected.map { ProjectReferenceLibrary.uniqueSlug(for: $0.name, in: project) } ?? ""
            errorText = ""
        }
        .padding(24).frame(width: 600, height: 420).disabled(importing)
        .interactiveDismissDisabled(importing)
    }

    private func collisionOptions(for asset: ReferenceAssetRecord, existing: ReferenceAssetRecord) -> some View {
        let newer = ProjectReferenceLibrary.canUpdate(existing, from: asset)
        let canRestore = ProjectReferenceLibrary.sameBuild(existing, as: asset)
            && ProjectReferenceSources.load(for: existing, in: project) == nil
            && hasSourceMedia(for: asset)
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
                Button(canRestore ? "Import Source Media" : "Update Existing") { importBuild(asset, as: existing.slug) }
                    .disabled(!newer && !canRestore)
                Spacer()
                TextField("New slug", text: $copyName).textFieldStyle(.roundedBorder)
                Button("Import as Separate Copy") {
                    let slug = ProjectReferenceLibrary.uniqueSlug(for: copyName, in: project)
                    importBuild(asset, as: slug)
                }
                .disabled(copyName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
    }

    private func hasSourceMedia(for asset: ReferenceAssetRecord) -> Bool {
        guard let sourceProject else { return false }
        let accessed = sourceProject.startAccessingSecurityScopedResource()
        defer { if accessed { sourceProject.stopAccessingSecurityScopedResource() } }
        return ProjectReferenceSources.load(for: asset, in: sourceProject) != nil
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
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        sourceProject = folder
        assets = ProjectReferenceLibrary.records(in: folder)
        selectedSlug = assets.first?.slug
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
