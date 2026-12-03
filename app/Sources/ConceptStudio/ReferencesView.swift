import AppKit
import ConceptCore
import ShotsMedia
import SwiftUI

struct ReferencesView: View {
    @Bindable var session: StudioSession

    @State private var assets: [ReferenceAssetRecord] = []
    @State private var bundles: [ReferenceBundleRecord] = []
    @State private var editor: ReferenceEditorSelection?
    @State private var importing = false
    @State private var assembling = false
    @State private var removing: ReferenceAssetRecord?
    @State private var errorText = ""

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                actions
                if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
                StudioSection(title: "Reference assets") {
                    if assets.isEmpty {
                        StudioNotice("Add media to build your first reference, or import one from another project.")
                    } else {
                        ForEach(assets) { assetRow($0) }
                    }
                }
                StudioSection(title: "Scene bundles") {
                    if bundles.isEmpty {
                        Text("Assemble built RefPacks into a scene bundle.")
                            .foregroundStyle(StudioStyle.supportingText)
                    } else {
                        ForEach(bundles) { bundle in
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
        .onAppear(perform: refresh)
        .sheet(item: $editor, onDismiss: refresh) { selection in
            if let concept = selection.concept {
                ReferenceAssetSheet(session: session, concept: concept)
            } else {
                ProjectReferenceEditor(session: session, asset: selection.asset, onBuild: refresh)
            }
        }
        .sheet(isPresented: $importing, onDismiss: refresh) {
            if let project = session.project {
                ReferenceImportSheet(project: project.directory, onImport: refresh)
            }
        }
        .sheet(isPresented: $assembling) {
            SceneBundleSheet(session: session, onExport: refresh)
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

    private var actions: some View {
        HStack {
            Button("Add Reference…", systemImage: "plus") { editor = ReferenceEditorSelection() }
                .buttonStyle(.borderedProminent)
                .disabled(session.busy)
            Button("Import from Project…", systemImage: "square.and.arrow.down") { importing = true }
                .disabled(session.busy)
            Button("Assemble Scene Bundle…", systemImage: "shippingbox") { assembling = true }
                .disabled(!assets.contains { $0.artifactURL(for: .refpackVisual) != nil || $0.hasRefPackAudio })
            Spacer()
            Button("Cloud GPU", systemImage: "cpu") { session.showTraining(.pods) }
        }
    }

    private func assetRow(_ asset: ReferenceAssetRecord) -> some View {
        let request = savedRequest(for: asset)
        let concept = request == nil ? legacyConcept(for: asset) : nil
        let canRebuild = request != nil || concept != nil
        return PrintPanel(padding: 12) {
            HStack(alignment: .center, spacing: 12) {
                if let preview = asset.previewURL {
                    PhotoView(url: preview, fill: true).frame(width: 64, height: 64).clipped()
                }
                VStack(alignment: .leading, spacing: 4) {
                    Text("\(asset.name) · \(asset.role.displayName)").font(.headline)
                    HStack(spacing: 10) {
                        Text(asset.slug)
                        Text("RefPack \(asset.totalTokensRefPack) tokens · RefMod \(asset.totalTokensRefMod) tokens")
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
                        if let concept { editor = ReferenceEditorSelection(concept: concept) }
                    }
                    .disabled(session
                        .busy || !canRebuild || (request != nil && session.gpu.referenceAssetUnavailableReason != nil))
                    if !canRebuild {
                        Button("Add Source Media…") { editor = ReferenceEditorSelection(asset: asset) }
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
        guard let project = session.project else { return }
        assets = ProjectReferenceLibrary.records(in: project.directory)
        bundles = ReferenceAssetCatalog.scanBundles(in: ReferenceAssetPaths.rootFolder(in: project.directory))
    }

    private func savedRequest(for asset: ReferenceAssetRecord) -> ReferenceAssetBuildRequest? {
        guard let project = session.project else { return nil }
        return ProjectReferenceSources.load(for: asset, in: project.directory)
    }

    private func legacyConcept(for asset: ReferenceAssetRecord) -> Concept? {
        guard let project = session.project, let trigger = asset.receipt.trigger,
              let concept = project.job.concepts.first(where: { $0.trigger == trigger }),
              session.projectState.builtReferenceAssets.contains(where: {
                  $0.trigger == trigger && $0.directoryURL(in: project.directory) == asset.buildDirectory
              }),
              let request = try? StudioSession.makeReferenceAssetBuildRequest(
                  for: concept, config: session.projectState.referenceConfig(for: concept), in: project
              ),
              (try? GPUWorkspace.validateReferenceAssetRequest(request, in: project.directory)) != nil
        else { return nil }
        return concept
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
    var asset: ReferenceAssetRecord?
    var concept: Concept?
}
