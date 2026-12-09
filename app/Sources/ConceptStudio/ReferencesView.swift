import AppKit
import ConceptCore
import ShotsMedia
import SwiftUI

struct ReferencesView: View {
    @Bindable var session: StudioSession

    @State private var library: ReferenceScreenLibrary?
    @State private var revision = 0
    @State private var editor: ReferenceEditorSelection?
    @State private var importing = false
    @State private var assembling = false
    @State private var removing: ReferenceAssetRecord?
    @State private var errorText = ""

    var body: some View {
        let bundleEntries = library?.entries.map(\.entry).filter(\.hasRefPack) ?? []
        return ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                actions(canAssemble: !bundleEntries.isEmpty)
                if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
                StudioSection(title: "Reference assets") {
                    if library == nil {
                        ProgressView().controlSize(.small)
                    } else if library?.entries.isEmpty == true {
                        StudioNotice("Add media to build your first reference, or import one from another project.")
                    } else {
                        ForEach(library?.entries ?? []) { assetRow($0) }
                    }
                }
                StudioSection(title: "Scene bundles") {
                    if library?.bundles.isEmpty == true {
                        Text("Assemble built RefPacks into a scene bundle.")
                            .foregroundStyle(StudioStyle.supportingText)
                    } else {
                        ForEach(library?.bundles ?? []) { bundle in
                            HStack {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(bundle.slug).font(.headline)
                                    Text(bundle.groups.map(\.name).joined(separator: ", "))
                                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                                }
                                Spacer()
                                Button("Reveal in Finder") {
                                    NSWorkspace.shared.activateFileViewerSelecting([bundle.url])
                                }
                            }
                        }
                    }
                }
            }
            .padding(24)
        }
        .task(id: revision) { await loadLibrary() }
        .sheet(item: $editor) { selection in
            if let concept = selection.concept {
                ReferenceAssetSheet(
                    session: session, concept: concept, restoration: selection.restoration, onBuild: refresh
                )
            } else {
                ProjectReferenceEditor(
                    session: session, entry: selection.entry, restoration: selection.restoration, onBuild: refresh
                )
            }
        }
        .sheet(isPresented: $importing) {
            if let project = session.project, let library {
                ReferenceImportSheet(
                    project: project.directory,
                    destination: library.entries.map(\.entry),
                    onImport: refresh
                )
            }
        }
        .sheet(isPresented: $assembling) {
            SceneBundleSheet(session: session, availableEntries: bundleEntries, onExport: refresh)
        }
        .alert("Remove reference?", isPresented: Binding(
            get: { removing != nil }, set: { if !$0 { removing = nil } }
        ), presenting: removing) { asset in
            Button("Remove", role: .destructive) { remove(asset) }
            Button("Cancel", role: .cancel) {}
        } message: { asset in
            let scenes = scenesUsing(asset.slug)
            if scenes.isEmpty {
                Text("Move the builds and local reference sources for “\(asset.name)” to the Trash?")
            } else {
                Text(
                    "“\(asset.name)” is used in \(scenes.joined(separator: ", ")). "
                        + "Its Shots bindings will be missing until the slug is restored or replaced."
                )
            }
        }
    }

    private func actions(canAssemble: Bool) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Button("Add Reference…", systemImage: "plus") { editor = ReferenceEditorSelection() }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(session.busy)
                Button("Import from Project…", systemImage: "square.and.arrow.down") { importing = true }
                    .disabled(session.busy || library == nil)
                Button("Assemble Scene Bundle…", systemImage: "shippingbox") { assembling = true }
                    .disabled(!canAssemble)
                Spacer()
                Button("Cloud GPU", systemImage: "cpu") { session.showTraining(.pods) }
            }
            if library != nil, !canAssemble {
                Text("Build or import a RefPack to assemble a scene bundle.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
        }
    }

    private func assetRow(_ row: ReferenceScreenLibrary.Row) -> some View {
        let entry = row.entry
        let asset = entry.asset
        let request = entry.rebuildRequest
        let canRebuild = request != nil || row.legacyConcept != nil
        return PrintPanel(padding: 12) {
            HStack(alignment: .center, spacing: 12) {
                if let preview = entry.previewURL {
                    PhotoView(url: preview, fill: true).frame(width: 64, height: 64).clipped()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(asset.name) · \(asset.role.displayName)").font(.headline)
                    HStack(spacing: 10) {
                        Text(asset.slug)
                        Text("RefPack \(entry.refPackTokens) tokens · RefMod \(entry.refModTokens) tokens")
                            .monospacedDigit()
                        if let date = asset.receipt.createdAt.flatMap({ try? Date.ISO8601FormatStyle().parse($0) }) {
                            Text(date.formatted(date: .abbreviated, time: .shortened))
                        }
                    }
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    if !canRebuild {
                        Text("Source media is missing. Re-import the reference or add source media to rebuild.")
                            .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    }
                }
                Spacer()
                Menu("Actions") {
                    Button("Rebuild") {
                        if let request { rebuild(request) }
                        if let concept = row.legacyConcept {
                            editor = ReferenceEditorSelection(concept: concept, restoration: row.restoration)
                        }
                    }
                    .disabled(session
                        .busy || !canRebuild || (request != nil && session.gpu.referenceAssetUnavailableReason != nil))
                    if !canRebuild {
                        Button("Add Source Media…") {
                            editor = ReferenceEditorSelection(entry: entry, restoration: row.restoration)
                        }
                        .disabled(session.busy)
                    }
                    Button("Reveal in Finder") {
                        NSWorkspace.shared.activateFileViewerSelecting([asset.buildDirectory])
                    }
                    Button("Remove…", role: .destructive) { removing = asset }
                        .disabled(session.busy)
                }
                .fixedSize()
                .accessibilityLabel("Actions for \(asset.name)")
            }
        }
    }

    private func refresh() {
        revision += 1
    }

    private func loadLibrary() async {
        guard let project = session.project else { return }
        let state = session.projectState
        let refreshed = await Task.detached(priority: .userInitiated) {
            ReferenceScreenLibrary(project: project, state: state)
        }.value
        guard !Task.isCancelled else { return }
        library = refreshed
    }

    private func rebuild(_ request: ReferenceAssetBuildRequest) {
        errorText = ""
        session.buildReferenceAsset(
            request, onProgress: { _ in }, onSuccess: { _ in refresh() },
            onFailure: { errorText = $0 }
        )
    }

    private func scenesUsing(_ slug: String) -> [String] {
        (session.shots?.document.scenes ?? []).filter { scene in
            scene.entities.contains(where: { $0.referenceAssetSlug == slug })
                || scene.shots.contains(where: { $0.referenceAssetSlugs.contains(slug) })
        }.map(\.name)
    }

    private func remove(_ asset: ReferenceAssetRecord) {
        guard let project = session.project else { return }
        do {
            try ProjectReferenceLibrary.remove(asset.slug, in: project.directory)
            session.updateProjectState { $0.builtReferenceAssets.removeAll { $0.slug == asset.slug } }
            errorText = ""
        } catch {
            errorText = StudioSession.describe(error)
        }
        refresh()
    }
}

private struct ReferenceEditorSelection: Identifiable {
    let id = UUID()
    var entry: ReferenceLibraryEntry?
    var concept: Concept?
    var restoration: ReferenceSourceRestoration?
}
