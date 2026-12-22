import ShotsMedia
import SwiftUI

struct CastAssetCopySheet: View {
    @Bindable var session: StudioSession
    let onImport: (ProductionAsset) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var source: URL?
    @State private var assets: [ProductionAsset] = []
    @State private var builds: [ReferenceLibraryEntry] = []
    @State private var destinationBuilds: [ReferenceLibraryEntry] = []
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
                            Text(asset.title)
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
                if let imported = builds.first(where: { $0.id == selected.slug }),
                   let local = destinationBuilds.first(where: {
                       $0.id == selected.slug && $0.asset.role == imported.asset.role
                   }), let existing = project.assets.first(where: { $0.slug == local.id }) {
                    if local.canRestoreSources(from: imported) {
                        Text("The source has the original media for this build.")
                        Button("Import source media") { update(imported.asset, for: existing) }
                    } else if ProjectReferenceLibrary.canUpdate(local.asset, from: imported.asset) {
                        Text("Updating the existing build keeps its asset and shot bindings.")
                        Button("Update existing build") { update(imported.asset, for: existing) }
                    }
                }
            }
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            if working { ProgressView("Copying files…") }
            HStack {
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                Button("Import as separate copy") { copy() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(selected == nil)
            }
        }
        .padding(24).frame(width: 550, height: 440)
        .disabled(working).interactiveDismissDisabled(working)
    }

    private func chooseFolder() {
        guard let destination = session.production?.directory,
              let url = ProjectAccess.chooseFolder(prompt: "Choose source") else { return }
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
            builds = ProjectReferenceLibrary.records(in: url).map { ReferenceLibraryEntry(asset: $0, in: url) }
            destinationBuilds = ProjectReferenceLibrary.records(in: destination).map {
                ReferenceLibraryEntry(asset: $0, in: destination)
            }
            for build in builds.map(\.asset) where !assets.contains(where: { $0.slug == build.slug }) {
                assets.append(ProductionAsset(
                    assetID: UUID(),
                    slug: build.slug,
                    name: build.name,
                    role: build.role,
                    description: build.description,
                    // A built RefPack's text is the text it was built with, never notes still to rewrite.
                    descriptionByCaptioner: true
                ))
            }
            selection = assets.first?.id
        } catch { errorText = StudioSession.describe(error) }
    }

    private func copy() {
        guard let project = session.production, let selected, let source else { return }
        let build = builds.first { $0.id == selected.slug }?.asset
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
