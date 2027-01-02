import PrevisCore
import ShotsMedia
import SwiftUI

/// A result stands until the words or the cast it was about change.
private struct WordingInput: Hashable {
    let shot: ShotID
    let words: String
    let cast: [String]

    init(shot: ShotID, words: String, routes: [ShotRoute]) {
        self.shot = shot
        self.words = words
        cast = routes.map { "\($0.slug)\n\($0.wornBy ?? "")\n\($0.method.rawValue)\n\($0.buildID ?? "")" }
    }
}

struct ShotCastStep: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let shot: Shot
    @Binding var plan: ShotPlan
    /// For a larger step. It throws what setting `plan` only shows, so the whole step is dropped.
    let savePlan: (ShotPlan) throws -> Void
    let remove: (String) -> Void
    @State private var selected: String?

    private var selectedIndex: Int? {
        plan.routes.firstIndex { $0.slug == selected } ?? plan.routes.indices.first
    }

    private var takeVariant: H3VideoVariant {
        H3VideoVariant(hasRefPack: plan.routes.contains { $0.method == .refpack })
    }

    private var referenceUsage: ShotReferenceUsage.Report? {
        guard shot.model == .h3, let scene = store.currentScene else { return nil }
        return try? project.h3ReferenceUsage(scene: scene, shot: shot, plan: plan)
    }

    var body: some View {
        let usageReport = referenceUsage
        ShotStepColumns(minimumSideWidth: 212) {
            ShotColumnHeading("In this shot", help: ShotStepHelp.cast)
            routes(usageReport: usageReport)
            if let usageReport {
                Divider()
                ShotCastReferenceUsageSummary(report: usageReport)
            }
            if let scene = store.currentScene {
                ShotWordingCheckView(
                    session: session,
                    film: FilmFacts(project: project, openScene: scene, openPlans: [shot.id: plan]),
                    place: FactPlace(scene: scene.id, shot: shot.id), name: shot.name, words: plan.shotText(for: shot)
                ).id(WordingInput(shot: shot.id, words: plan.shotText(for: shot), routes: plan.routes))
            }
            Divider()
            let unbound = project.assets.filter { asset in !plan.routes.contains { $0.slug == asset.slug } }
            Menu {
                ForEach(unbound) { asset in
                    Button(asset.title) {
                        do {
                            var updated = plan
                            updated.routes.append(project.defaultRoute(for: asset.slug, model: shot.model))
                            let scene = store.currentScene.map { project.sceneCast($0.id) } ?? []
                            if let person = scene.first(where: { $0.slug == asset.slug })?.wornBy {
                                updated.assignOutfit(asset.slug, to: person, assets: project.assets)
                            }
                            try store.together(named: "Add to shot", shot: shot.id) {
                                let slugs = shot.referenceAssetSlugs + [asset.slug]
                                try store.perform(.setShotReferenceAssets(shot.id, slugs))
                                try savePlan(updated)
                            }
                            selected = asset.slug
                        } catch { session.show(error) }
                    }
                }
            } label: {
                Label("Add from Cast & World", systemImage: "plus")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).controlSize(.small)
            .disabled(store.isReadOnly || unbound.isEmpty)
            if let scene = store.currentScene {
                SceneCastControls(
                    session: session, project: project, store: store, scene: scene, shot: shot, plan: plan
                ).disabled(store.isReadOnly)
                Divider()
                ShotReferenceSheetStatusRow(
                    project: project,
                    scene: scene,
                    shot: shot,
                    plan: plan,
                    isReadOnly: store.isReadOnly
                )
            }
        } center: {
            if let selectedIndex {
                let route = plan.routes[selectedIndex]
                if let asset = project.assets.first(where: { $0.slug == route.slug }) {
                    ShotCastPreview(
                        asset: asset,
                        project: project,
                        route: route,
                        usages: usageReport?.usages(forSlug: route.slug) ?? [],
                        hasApprovedPrompt: usageReport?.hasApprovedPrompt ?? false
                    )
                    .id(asset.id)
                } else {
                    ShotColumnHeading(route.slug, help: ShotStepHelp.pictures)
                }
            } else {
                ShotColumnHeading("RefPack preview", help: ShotStepHelp.pictures)
            }
        } right: {
            ShotColumnHeading("Use")
            if let selectedIndex {
                let route = plan.routes[selectedIndex]
                let slug = route.slug
                ShotAppearancePicker(project: project, slug: slug) { next in
                    do {
                        try project.recast(shot, to: project.swapping(slug, for: next, in: plan.cast), in: store)
                        selected = next
                    } catch { session.show(error) }
                }.disabled(store.isReadOnly).help("Only this shot changes.")
                ShotRouteEditor(
                    session: session, project: project, route: Binding(
                        get: { plan.routes.first { $0.slug == slug } ?? route },
                        set: { changed in
                            if let index = plan.routes.firstIndex(where: { $0.slug == slug }) {
                                plan.routes[index] = changed
                            }
                        }
                    ),
                    takeVariant: takeVariant, model: shot.model,
                    outfits: plan.routes.compactMap { route in
                        project.assets.first { $0.slug == route.slug && $0.role == .outfit }
                    },
                    wornOutfit: Binding(
                        get: { plan.outfit(wornBy: slug) },
                        set: { plan.assignOutfit($0, to: slug, assets: project.assets) }
                    ),
                    clips: usageReport?.usages(forSlug: slug).compactMap(\.group.videos).flatMap(\.self) ?? []
                ).id(slug + ":" + shot.model.rawValue).disabled(store.isReadOnly)
                if let scene = store.currentScene, let issue = plan.removalIssue(for: slug, in: scene) {
                    Text(issue).font(.caption).fixedSize(horizontal: false, vertical: true)
                } else {
                    Button("Remove from shot") { remove(slug) }
                        .disabled(store.isReadOnly)
                        .help("Keep the asset in Cast & World and in other shots.")
                }
            }
        }.textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private func routes(usageReport: ShotReferenceUsage.Report?) -> some View {
        let groups = Dictionary(grouping: plan.routes) { route in
            GroupTitle(project.assets.first { $0.slug == route.slug }?.role)
        }
        // Keep the project’s shot bindings in their stored order within each role.
        ForEach(GroupTitle.allCases.filter { groups[$0] != nil }, id: \.self) { group in
            VStack(alignment: .leading, spacing: 3) {
                Text(group.rawValue).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(groups[group] ?? []) { route in
                    row(route, usageReport: usageReport)
                }
            }
        }
    }

    private func row(_ route: ShotRoute, usageReport: ShotReferenceUsage.Report?) -> some View {
        let asset = project.assets.first { $0.slug == route.slug }
        let preview = (try? asset?.pictures.first?.source(in: project.directory))
            ?? project.refPackBuilds(slug: route.slug).first?.previewURL
        let current = selectedIndex.map { plan.routes[$0].id == route.id } ?? false
        let issue = project.routeIssue(for: route, model: shot.model, adapterFolder: session.adapterLibrary.resolve)
            ?? (shot.model == .h3 ? project.adapterVariantWarning(
                for: route, takeVariant: takeVariant, adapterFolder: session.adapterLibrary.resolve
            ) : nil)
        let routeUsages = usageReport?.usages(forSlug: route.slug) ?? []
        let unaddressedNote: String? = if usageReport?.hasApprovedPrompt == true,
                                          let unaddressed = routeUsages.first(where: \.isUnaddressed) {
            unaddressed.retentionConsequence
        } else {
            nil
        }
        let tagPreview = routeUsages.first?.primaryLabel
        return Button { selected = route.id } label: {
            HStack(spacing: 7) {
                Group {
                    if let preview {
                        PhotoView(url: preview, fill: true)
                    } else {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 32, height: 32).background(InstantPrint.chip)
                .clipShape(RoundedRectangle(cornerRadius: 5)).accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 1) {
                    Text(asset?.title ?? route.slug).font(.callout).lineLimit(2)
                    if let tagPreview {
                        Text(tagPreview).font(.caption2.monospaced()).foregroundStyle(.secondary)
                    }
                }
                Spacer(minLength: 0)
                if let issue {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(InstantPrint.attentionText)
                        .accessibilityLabel(issue)
                } else if let unaddressedNote {
                    Image(systemName: "info.circle")
                        .font(.caption).foregroundStyle(InstantPrint.attentionText)
                        .accessibilityLabel(unaddressedNote)
                }
                Text(route.method.title).font(.caption).fixedSize()
                    .foregroundStyle(InstantPrint.chipText)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(5).frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? InstantPrint.developer.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(issue ?? unaddressedNote ?? "").accessibilityAddTraits(current ? .isSelected : [])
    }

    private enum GroupTitle: String, CaseIterable {
        case cast = "Cast"
        case outfits = "Outfits"
        case items = "Items"
        case location = "Location"
        case styles = "Styles"
        case other = "Other references"

        init(_ role: ReferenceAssetRole?) {
            self = switch role {
            case .character, .subject: .cast
            case .outfit: .outfits
            case .item: .items
            case .location: .location
            case .style: .styles
            default: .other
            }
        }
    }
}

private struct ShotCastPreview: View {
    let asset: ProductionAsset
    let project: ProductionProject
    let route: ShotRoute
    let usages: [ShotReferenceUsage.GroupUsage]
    let hasApprovedPrompt: Bool
    @State private var inspected: UUID?

    private var selected: ProductionPicture? {
        asset.pictures.first { $0.id == inspected } ?? asset.pictures.first
    }

    private var activeRefPack: ReferenceAssetRecord? {
        let builds = project.refPackBuilds(slug: asset.slug)
        if let buildID = route.buildID {
            return builds.first { $0.buildDirectory.lastPathComponent == buildID }
        }
        return builds.first
    }

    var body: some View {
        PrintPanel {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(asset.title).font(.title3.weight(.semibold)).foregroundStyle(.primary)
                            .accessibilityAddTraits(.isHeader)
                        ShotInfo(ShotStepHelp.pictures)
                    }
                    if route.method == .refpack {
                        if let build = activeRefPack {
                            Text("\(asset.role.displayName) · RefPack \(build.totalTokensRefPack) tokens")
                                .monospacedDigit()
                            let text = asset.description
                            if !text.isEmpty {
                                Text(text).foregroundStyle(.primary).fixedSize(horizontal: false, vertical: true)
                            }
                        } else {
                            Text("\(asset.role.displayName) · Build a RefPack in Cast & World")
                        }
                    } else if route.method == .textOnly {
                        Text(asset.description.isEmpty ? asset.name : asset.description)
                    } else if let adapter = asset.hubAdapters.first(where: { $0.id == route.importedAdapterID }) {
                        Text("\(adapter.name) · \(adapter.variant.title)").lineLimit(1).truncationMode(.middle)
                        if !adapter.trigger.isEmpty { Text(adapter.trigger).textSelection(.enabled) }
                    } else if let run = route.runID, let checkpoint = route.checkpoint {
                        let label = "\(run) · \(ShotRoute.checkpointTitle(checkpoint))"
                        Text(label).lineLimit(1).truncationMode(.middle).help(label).textSelection(.enabled)
                    } else {
                        Text("Choose a run and checkpoint")
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                if !usages.isEmpty {
                    ShotCastGroupUsageDetail(usages: usages, hasApprovedPrompt: hasApprovedPrompt)
                }
                if let selected {
                    VStack(alignment: .leading, spacing: 8) {
                        image(selected, fill: false).aspectRatio(4 / 3, contentMode: .fit)
                            .background(InstantPrint.chip)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        strip(selected)
                    }
                } else if let preview = activeRefPack?.previewURL {
                    PhotoView(url: preview, fill: false).aspectRatio(4 / 3, contentMode: .fit)
                        .background(InstantPrint.chip)
                        .clipShape(RoundedRectangle(cornerRadius: 7))
                }
            }
        }
    }

    private func strip(_ selected: ProductionPicture) -> some View {
        HStack(spacing: 0) {
            ForEach(asset.pictures) { picture in
                Button { inspected = picture.id } label: {
                    image(picture, fill: true).aspectRatio(1, contentMode: .fit)
                        .clipShape(RoundedRectangle(cornerRadius: 5))
                        .overlay {
                            if picture.id == selected.id {
                                RoundedRectangle(cornerRadius: 5).strokeBorder(InstantPrint.developer, lineWidth: 2)
                            }
                        }
                }
                .buttonStyle(.plain).padding(2).frame(maxWidth: 80)
                .accessibilityLabel(picture.name)
                .accessibilityAddTraits(picture.id == selected.id ? .isSelected : [])
            }
        }
    }

    @ViewBuilder private func image(_ picture: ProductionPicture, fill: Bool) -> some View {
        if let url = try? picture.source(in: project.directory) {
            PhotoView(url: url, fill: fill)
        } else {
            Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(picture.name)
        }
    }
}
