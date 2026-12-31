import ConceptCore
import ShotsMedia
import SwiftUI

/// One H3 Image adapter an asset can bring to a picture.
struct StillAdapterChoice: Identifiable, Equatable {
    let id: String
    let title: String
    let route: ShotRoute

    /// Imported adapters, then checkpoints of the asset's own training runs, newest run first.
    @MainActor
    static func choices(for asset: ProductionAsset, folder: URL?) -> [Self] {
        let imported = asset.hubAdapters.filter { $0.isCompatible(with: .h3Image) }.reversed().map { adapter in
            Self(
                id: adapter.id.uuidString, title: "\(adapter.name) · \(adapter.source.commit.prefix(7))",
                route: ShotRoute(slug: asset.slug, method: .adapter, importedAdapterID: adapter.id)
            )
        }
        guard let folder else { return Array(imported) }
        let saved = ShotPlan.checkpoints(in: folder, model: .h3Image)
        let newest = ShotPlan.newestCheckpoint(in: folder, choices: saved)
        let trained = saved.flatMap { run, paths in
            paths.map { path in
                Self(
                    id: "\(run)/\(path)", title: "\(run) · \(ShotRoute.checkpointTitle(path))",
                    route: ShotRoute(slug: asset.slug, method: .adapter, runID: run, checkpoint: path)
                )
            }
        }.sorted { left, right in
            let first = newest.map { "\($0.run)/\($0.path)" }
            return (left.id == first ? 0 : 1, left.id) < (right.id == first ? 0 : 1, right.id)
        }
        return imported + trained
    }

    static func id(of route: ShotRoute) -> String {
        route.importedAdapterID?.uuidString ?? "\(route.runID ?? "")/\(route.checkpoint ?? "")"
    }
}

/// How one asset takes part in an H3 Image picture: from its pictures, from an adapter, or not at all.
struct StillCastRow: View {
    let asset: ProductionAsset
    let builds: [ReferenceAssetRecord]
    let adapters: [StillAdapterChoice]
    /// Repositories with a published H3 Image adapter of this asset that isn't on this Mac.
    let published: [TrainedModel]
    let people: [ProductionAsset]
    let adaptersReady: Bool
    let route: ShotRoute?
    let select: (ShotRoute?) -> Void
    let wear: (String) -> Void
    let fetch: (TrainedModel) -> Void

    private var usable: [StillAdapterChoice] {
        adaptersReady ? adapters : []
    }

    private var packRoute: ShotRoute? {
        builds.first.map { ShotRoute(slug: asset.slug, buildID: $0.buildDirectory.lastPathComponent) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(isOn: Binding(get: { route != nil }, set: { active in
                select(active ? packRoute ?? usable.first?.route : nil)
            })) {
                Text(asset.title)
                Text(asset.role.title).foregroundStyle(.secondary)
            }
            .accessibilityLabel(asset.title).disabled(route == nil && missing != nil)
            if let missing { Text(missing).font(.caption).foregroundStyle(.secondary) }
            if let route { settings(route) }
            if adaptersReady, adapters.isEmpty {
                ForEach(published) { trained in
                    if case let .hub(repo) = trained.place {
                        Button("Get \(repo) from Hugging Face…") { fetch(trained) }.buttonStyle(.link)
                    }
                }
            }
        }
    }

    /// Why this asset can't be in the picture.
    private var missing: String? {
        if !builds.isEmpty || !usable.isEmpty { return nil }
        if let limit = AdapterModel.h3Image.limit(loadsAdapters: adaptersReady) {
            return adapters.isEmpty ? "Needs a visual RefPack." : limit + " Build a visual RefPack."
        }
        if let other = asset.hubAdapters.last {
            return "Its adapter is for \(other.variant.purpose) and can’t make H3 Image pictures."
        }
        return "Needs a visual RefPack or an H3 Image adapter."
    }

    @ViewBuilder private func settings(_ route: ShotRoute) -> some View {
        if !builds.isEmpty, !usable.isEmpty {
            Picker("Use", selection: Binding(get: { route.method }, set: { method in
                select(method == .refpack ? packRoute : usable.first?.route)
            })) {
                Text("RefPack").tag(ShotRoute.Method.refpack)
                Text("Adapter").tag(ShotRoute.Method.adapter)
            }.pickerStyle(.segmented)
        }
        if route.method == .refpack, builds.count > 1 {
            Picker("Build", selection: Binding(get: { route.buildID ?? "" }, set: { value in
                var updated = route
                updated.buildID = value
                select(updated)
            })) {
                ForEach(builds, id: \.buildDirectory) { build in
                    Text(build.buildDirectory.lastPathComponent).tag(build.buildDirectory.lastPathComponent)
                }
            }
        }
        if route.method == .adapter {
            Picker("Adapter", selection: Binding(get: { StillAdapterChoice.id(of: route) }, set: { id in
                guard var updated = usable.first(where: { $0.id == id })?.route.worn(by: route.wornBy) else { return }
                updated.strength = route.strength
                select(updated)
            })) {
                ForEach(usable) { Text($0.title).tag($0.id) }
            }
            LabeledContent("Strength") {
                TextField("Strength", value: Binding(get: { route.strength }, set: { value in
                    var updated = route
                    updated.strength = value
                    select(updated)
                }), format: .number).frame(width: 64).labelsHidden()
            }.help("1 is the strength it was trained at. Lower it if the picture looks stiff or overdone.")
        }
        if asset.role == .outfit, route.method == .refpack {
            Picker("Worn by", selection: Binding(get: { route.wornBy ?? "" }, set: { wear($0) })) {
                if route.wornBy == nil { Text("Select a character").tag("") }
                ForEach(people) { Text($0.title).tag($0.slug) }
            }
        }
    }
}
