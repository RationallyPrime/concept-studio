import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

extension EnvironmentValues {
    @Entry var productionCast: [ProductionAsset] = []
}

/// Entity inspector picker binding `entity.referenceAssetSlug` to a built asset in `.conceptstudio/reference-assets/`.
struct ShotsEntityReferencePicker: View {
    let store: ShotsStore
    let entity: PrevisEntity
    let projectDirectory: URL?
    @Environment(\.productionCast) private var productionCast
    @State private var assets: [ReferenceAssetRecord] = []
    private var unbuilt: [ProductionAsset] {
        productionCast.filter { candidate in !assets.contains { $0.slug == candidate.slug } }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("Reference asset", selection: Binding(
                get: { entity.referenceAssetSlug ?? "" },
                set: { store.run(.setEntityReferenceAsset(entity.id, $0.isEmpty ? nil : $0)) }
            )) {
                Text("None").tag("")
                if let current = entity.referenceAssetSlug, !current.isEmpty,
                   !assets.contains(where: { $0.slug == current }), !unbuilt.contains(where: { $0.slug == current }) {
                    Text("\(current) (not built)").tag(current)
                }
                ForEach(unbuilt) { asset in
                    Text("\(asset.name) (planning only)").tag(asset.slug)
                }
                ForEach(assets) { asset in
                    Text("\(asset.name) (\(asset.role.displayName))").tag(asset.slug)
                }
            }
            .help("Bind a built H3 reference asset to this entity so exported shot packages and prompts use it.")

            if let bound = assets.first(where: { $0.slug == entity.referenceAssetSlug }) {
                Text(Self.assetSummary(bound))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if let plan = unbuilt.first(where: { $0.slug == entity.referenceAssetSlug }) {
                Text("\(plan.name) is linked for planning. Build a reference to include it in an export.")
                    .font(.caption).foregroundStyle(.secondary)
            } else if let missing = entity.referenceAssetSlug, !missing.isEmpty {
                Label("Reference \"\(missing)\" is not built in this project.", systemImage: "exclamationmark.triangle")
                    .shotsAttention()
            } else if assets.isEmpty, unbuilt.isEmpty {
                Text("Build or import an asset in References to bind it here.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .task(id: projectDirectory) { refresh() }
        .onAppear { refresh() }
    }

    private func refresh() {
        assets = projectDirectory
            .map { ReferenceAssetCatalog.scan(in: ReferenceAssetCatalog.folder(inProject: $0)) } ?? []
    }

    private static func assetSummary(_ asset: ReferenceAssetRecord) -> String {
        var parts: [String] = []
        if asset.totalTokensRefPack > 0 {
            parts.append("\(asset.role.displayName) · \(asset.totalTokensRefPack) RefPack tokens")
        }
        if asset.totalTokensRefMod > 0 {
            let prefix = parts.isEmpty ? "\(asset.role.displayName) · " : ""
            parts.append("\(prefix)\(asset.totalTokensRefMod) RefMod tokens")
        }
        return parts.isEmpty ? asset.role.displayName : parts.joined(separator: ", ")
    }
}

/// Shot inspector section binding `shot.referenceAssetSlugs` and showing the deduplicated post-merge tag & token map.
struct ShotsShotReferenceSection: View {
    let store: ShotsStore
    let shot: Shot
    let projectDirectory: URL?
    @Environment(\.productionCast) private var productionCast
    @State private var assets: [ReferenceAssetRecord] = []

    private var entityBindings: [(entityName: String, slug: String)] {
        (store.currentScene?.entities ?? []).compactMap { entity in
            guard let slug = entity.referenceAssetSlug, !slug.isEmpty else { return nil }
            return (entity.name, slug)
        }
    }

    private var resolvedMap: ShotReferenceMap? {
        guard let scene = store.currentScene else { return nil }
        return ReferenceAssetCatalog.resolve(scene: scene, shot: shot, catalog: assets)
    }

    private var addableAssets: [ReferenceAssetRecord] {
        let existing = Set(shot.referenceAssetSlugs)
        return assets.filter { !existing.contains($0.slug) }
    }

    private var addableUnbuilt: [ProductionAsset] {
        let occupied = Set(assets.map(\.slug) + shot.referenceAssetSlugs)
        return productionCast.filter { !occupied.contains($0.slug) }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Reference assets").font(.headline).accessibilityAddTraits(.isHeader)
                .help("Attach built location, outfit, item, style, motion or audio reference assets to this shot. "
                    + "Entity bindings are merged and deduplicated automatically.")

            if !entityBindings.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    Text("From entities").font(.caption).foregroundStyle(.secondary)
                    ForEach(Array(entityBindings.enumerated()), id: \.offset) { _, binding in
                        let label = assets.first { $0.slug == binding.slug }?.name ?? binding.slug
                        Text("\(binding.entityName): \(label)")
                            .font(.caption)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }

            ForEach(shot.referenceAssetSlugs, id: \.self) { slug in
                let asset = assets.first { $0.slug == slug }
                HStack {
                    Text(asset.map { "\($0.name) (\($0.role.displayName))" } ?? "\(slug) (not built)")
                        .font(.callout)
                        .lineLimit(2)
                    Spacer()
                    Button("Remove") {
                        store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs.filter { $0 != slug }))
                    }
                    .controlSize(.small)
                    .accessibilityLabel("Remove reference asset \(asset?.name ?? slug)")
                }
            }

            if !addableAssets.isEmpty || !addableUnbuilt.isEmpty {
                Menu("Add reference asset") {
                    ForEach(addableUnbuilt) { asset in
                        Button("\(asset.name) (planning only)") {
                            store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                        }
                    }
                    ForEach(addableAssets) { asset in
                        Button("\(asset.name) (\(asset.role.displayName))") {
                            store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                        }
                    }
                }
                .controlSize(.small)
            } else if assets.isEmpty, productionCast.isEmpty {
                Text("Build or import an asset in References to attach it to this shot.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let map = resolvedMap, !map.isEmpty || !map.missingSlugs.isEmpty {
                summaryView(for: map)
            }
        }
        .task(id: projectDirectory) { refresh() }
        .onAppear { refresh() }
    }

    private func summaryView(for map: ShotReferenceMap) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            if !map.assets.isEmpty {
                Text(Self.tokenSummary(map))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if map.totalTokensRefPack > ReferenceAssetCatalog.h3AttentionTokenCeiling {
                    Label(
                        "RefPack total (\(map.totalTokensRefPack)) exceeds the "
                            + "\(ReferenceAssetCatalog.h3AttentionTokenCeiling)-token H3 attention ceiling.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .shotsAttention()
                }
                if Self.exceedsRefModCeiling(map) {
                    Label(
                        "RefMod total (\(map.totalTokensRefMod)) exceeds the "
                            + "\(ReferenceAssetCatalog.refModTokenLimit)-token RefMod limit.",
                        systemImage: "exclamationmark.triangle"
                    )
                    .shotsAttention()
                }
            }
            if !map.groups.isEmpty {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Post-merge tags").font(.caption).foregroundStyle(.secondary)
                    ForEach(map.orderedForPrompt) { group in
                        Text(Self.tagPreviewLine(group))
                            .font(.caption.monospaced())
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                Text("Exports with Allow Raw Prompt so dialogue and music stay intact.")
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if !map.missingSlugs.isEmpty {
                Label(
                    "Missing built assets: \(map.missingSlugs.joined(separator: ", ")).",
                    systemImage: "exclamationmark.triangle"
                )
                .shotsAttention()
            }
        }
    }

    private func refresh() {
        assets = projectDirectory
            .map { ReferenceAssetCatalog.scan(in: ReferenceAssetCatalog.folder(inProject: $0)) } ?? []
    }

    static func tokenSummary(_ map: ShotReferenceMap) -> String {
        var parts: [String] = []
        if map.totalTokensRefPack > 0 {
            parts.append("RefPack: \(map.totalTokensRefPack) tokens")
        }
        if map.audioTokens > 0 {
            parts.append("audio \(map.audioTokens)")
        }
        if map.totalTokensRefMod > 0 {
            parts.append("RefMod: \(map.totalTokensRefMod) tokens")
        }
        return parts.joined(separator: " · ")
    }

    static func exceedsRefModCeiling(_ map: ShotReferenceMap) -> Bool {
        map.totalTokensRefMod > ReferenceAssetCatalog.refModTokenLimit
    }

    static func tagPreviewLine(_ group: ShotReferenceMap.Group) -> String {
        let joined = group.tags.joined(separator: ", ")
        if let subjectTag = group.subjectTag {
            return "\(subjectTag) · \(group.name) (\(joined))"
        }
        return "\(joined) · \(group.name) (\(group.role.displayName))"
    }
}
