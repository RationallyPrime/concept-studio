import ShotsMedia
import SwiftUI

struct CastAssetCopySheet: View {
    @Bindable var session: StudioSession
    let onImport: (ProductionAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var assets: [ProductionAsset] = []
    @State private var builds: [ReferenceAssetRecord] = []
    @State private var selection: UUID?
    @State private var working = false
    @State private var errorText = ""

    private var selected: ProductionAsset? {
        assets.first { $0.id == selection }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Bring in from another project").font(.title2.weight(.semibold))
            Button("Choose source folder…", systemImage: "folder") { chooseFolder() }
            if let source {
                Text("From \(source.path)").lineLimit(2).truncationMode(.middle)
                if let project = session.production {
                    Text("Into \(project.directory.path)").lineLimit(2).truncationMode(.middle)
                }
                if assets.isEmpty {
                    StudioNotice("This folder has no Cast & World entries or built references.")
                } else {
                    List(assets, selection: $selection) { asset in
                        HStack {
                            Text(asset.name)
                            Text(asset.role.title).foregroundStyle(.secondary)
                            Spacer()
                            Text("\(asset.pictures.count) pictures").foregroundStyle(.secondary)
                        }.tag(asset.id)
                    }
                }
            }
            if let selected, let project = session.production {
                let slug = ProjectReferenceLibrary.uniqueSlug(
                    for: selected.slug,
                    in: project.directory,
                    occupiedSlugs: project.assets.map(\.slug)
                )
                if slug != selected.slug {
                    StudioNotice("“\(selected.slug)” is in use. The separate copy will use “\(slug)”.")
                }
                if let imported = builds.first(where: { $0.slug == selected.slug }),
                   let local = ProjectReferenceLibrary.records(in: project.directory).first(where: {
                       $0.slug == selected.slug && $0.role == imported.role
                   }), let existing = project.assets.first(where: { $0.slug == local.slug }),
                   ProjectReferenceLibrary.canUpdate(local, from: imported) {
                    Text("Updating the existing build keeps its asset and shot bindings.")
                    Button("Update existing build") { update(imported, for: existing) }
                }
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            if working { ProgressView("Copying files…") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Import as separate copy") { copy() }.keyboardShortcut(.defaultAction)
                    .disabled(selected == nil)
            }
        }
        .padding(24).frame(width: 550, height: 440)
        .disabled(working).interactiveDismissDisabled(working)
    }

    private func chooseFolder() {
        guard let url = ProjectAccess.chooseFolder(prompt: "Choose source") else { return }
        source = url
        selection = nil
        assets = []
        builds = []
        errorText = ""
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            guard url.resolvingSymlinksInPath().standardizedFileURL
                != session.production?.directory.resolvingSymlinksInPath().standardizedFileURL else {
                throw StudioError.message("Choose a different project folder.")
            }
            let kind = try ProjectFolderKind.identify(at: url)
            if kind == .production { assets = try ProductionProject.open(at: url).assets }
            guard kind != nil else { throw StudioError.message("Choose a production or adapter folder.") }
            builds = ProjectReferenceLibrary.records(in: url)
            for build in builds where !assets.contains(where: { $0.slug == build.slug }) {
                assets.append(ProductionAsset(
                    assetID: UUID(),
                    slug: build.slug,
                    name: build.name,
                    role: build.role,
                    description: build.description
                ))
            }
            selection = assets.first?.id
        } catch { errorText = StudioSession.describe(error) }
    }

    private func copy() {
        guard let project = session.production, let selected, let source else { return }
        let build = builds.first { $0.slug == selected.slug }
        working = true
        Task {
            defer { working = false }
            do {
                let (copied, changed) = try await Task.detached(priority: .userInitiated) {
                    var changed = project
                    let copied = try changed.copyAsset(selected, from: source, build: build)
                    return (copied, changed)
                }.value
                if session.production?.id == changed.id { session.production = changed; onImport(copied) }
                dismiss()
            } catch { errorText = StudioSession.describe(error) }
        }
    }

    private func update(_ build: ReferenceAssetRecord, for asset: ProductionAsset) {
        guard let project = session.production, let source else { return }
        working = true
        Task {
            defer { working = false }
            do {
                try await Task.detached(priority: .userInitiated) {
                    let destinationAccess = project.directory.startAccessingSecurityScopedResource()
                    defer { if destinationAccess { project.directory.stopAccessingSecurityScopedResource() } }
                    let access = source.startAccessingSecurityScopedResource()
                    defer { if access { source.stopAccessingSecurityScopedResource() } }
                    try ProjectReferenceLibrary.importBuild(
                        build,
                        from: source,
                        as: asset.slug,
                        into: project.directory
                    )
                }.value
                onImport(asset)
                dismiss()
            } catch { errorText = StudioSession.describe(error) }
        }
    }
}
