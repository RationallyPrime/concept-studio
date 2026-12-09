import PrevisCore
import ShotsMedia
import SwiftUI

struct ShotCastStep: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let shot: Shot
    @Binding var plan: ShotPlan
    @State private var selected: String?

    private var selectedIndex: Int? {
        plan.routes.firstIndex { $0.slug == selected } ?? plan.routes.indices.first
    }

    var body: some View {
        ShotStepColumns(minimumSideWidth: 212) {
            ShotColumnHeading("In this shot", help: ShotStepHelp.cast)
            routes
            Divider()
            let unbound = project.assets.filter { asset in !plan.routes.contains { $0.slug == asset.slug } }
            Menu {
                ForEach(unbound) { asset in
                    Button(asset.name) {
                        do {
                            try store.perform(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                            plan.routes.append(ShotRoute(slug: asset.slug, description: asset.description))
                            selected = asset.slug
                        } catch { session.errorMessage = StudioSession.describe(error) }
                    }
                }
            } label: {
                Label("Add from Cast & World", systemImage: "plus")
            }
            .menuStyle(.borderlessButton).menuIndicator(.hidden).controlSize(.small)
            .disabled(store.isReadOnly || unbound.isEmpty)
        } center: {
            if let selectedIndex {
                let route = plan.routes[selectedIndex]
                if let asset = project.assets.first(where: { $0.slug == route.slug }) {
                    ShotCastPictures(asset: asset, directory: project.directory, route: route)
                        .id(asset.id)
                } else {
                    ShotColumnHeading(route.slug, help: ShotStepHelp.pictures)
                }
            } else {
                ShotColumnHeading("Pictures", help: ShotStepHelp.pictures)
            }
        } right: {
            ShotColumnHeading("Use")
            if let selectedIndex {
                let slug = plan.routes[selectedIndex].slug
                ShotRouteEditor(
                    session: session, project: project, route: $plan.routes[selectedIndex],
                    outfits: plan.routes.compactMap { route in
                        project.assets.first { $0.slug == route.slug && $0.role == .outfit }
                    },
                    wornOutfit: Binding(
                        get: { plan.outfit(wornBy: slug) },
                        set: { plan.assignOutfit($0, to: slug, assets: project.assets) }
                    )
                ).id(slug).disabled(store.isReadOnly)
            }
            if session.advancedUser {
                ShotAdvancedControls(section: .references, plan: $plan).disabled(store.isReadOnly)
            }
        }.textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private var routes: some View {
        let groups = Dictionary(grouping: plan.routes) { route in
            GroupTitle(project.assets.first { $0.slug == route.slug }?.role)
        }
        // Keep the project’s shot bindings in their stored order within each role.
        ForEach(GroupTitle.allCases.filter { groups[$0] != nil }, id: \.self) { group in
            VStack(alignment: .leading, spacing: 3) {
                Text(group.rawValue).font(.callout.weight(.semibold)).foregroundStyle(.secondary)
                ForEach(groups[group] ?? []) { route in
                    row(route)
                }
            }
        }
    }

    private func row(_ route: ShotRoute) -> some View {
        let asset = project.assets.first { $0.slug == route.slug }
        let picture = asset?.pictures.first { $0.id == route.pictureID } ?? asset?.pictures.first
        let current = selectedIndex.map { plan.routes[$0].id == route.id } ?? false
        let issue = project.routeIssue(for: route, adapterFolder: session.adapterLibrary.resolve)
        return Button { selected = route.id } label: {
            HStack(spacing: 7) {
                Group {
                    if let url = try? picture?.source(in: project.directory) {
                        PhotoView(url: url, fill: true)
                    } else {
                        Image(systemName: "photo").foregroundStyle(.secondary)
                    }
                }
                .frame(width: 32, height: 32).background(InstantPrint.chip)
                .clipShape(RoundedRectangle(cornerRadius: 5)).accessibilityHidden(true)
                Text(asset?.name ?? route.slug).font(.callout).lineLimit(2)
                Spacer(minLength: 0)
                if let issue {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.caption).foregroundStyle(InstantPrint.attentionText)
                        .accessibilityLabel(issue)
                }
                Text(route.method.rawValue.capitalized).font(.caption).fixedSize()
                    .foregroundStyle(InstantPrint.chipText)
                    .padding(.horizontal, 5).padding(.vertical, 2)
                    .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 4))
            }
            .padding(5).frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? InstantPrint.developer.opacity(0.1) : .clear, in: RoundedRectangle(cornerRadius: 6))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain).help(issue ?? "").accessibilityAddTraits(current ? .isSelected : [])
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

private struct ShotCastPictures: View {
    let asset: ProductionAsset
    let directory: URL
    let route: ShotRoute
    @State private var inspected: UUID?

    private var selected: ProductionPicture? {
        asset.pictures.first { $0.id == (inspected ?? route.pictureID) } ?? asset.pictures.first
    }

    var body: some View {
        PrintPanel {
            VStack(alignment: .leading, spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 5) {
                        Text(asset.name).font(.title3.weight(.semibold)).foregroundStyle(.primary)
                            .accessibilityAddTraits(.isHeader)
                        ShotInfo(ShotStepHelp.pictures)
                    }
                    let count = asset.pictures.count
                    Text("\(asset.role.displayName) · \(count) \(count == 1 ? "picture" : "pictures")")
                    if route.method == .adapter {
                        if let run = route.runID, let checkpoint = route.checkpoint {
                            let label = "\(run) · \(ShotRoute.checkpointTitle(checkpoint))"
                            Text(label).lineLimit(1).truncationMode(.middle).help(label).textSelection(.enabled)
                        } else {
                            Text("Choose a run and checkpoint")
                        }
                    }
                }
                .font(.callout).foregroundStyle(.secondary)
                if let selected {
                    VStack(alignment: .leading, spacing: 8) {
                        image(selected, fill: false).aspectRatio(4 / 3, contentMode: .fit)
                            .background(InstantPrint.chip)
                            .clipShape(RoundedRectangle(cornerRadius: 7))
                        strip(selected)
                    }
                    .opacity(route.method == .text ? 0.5 : 1)
                }
            }
        }
        .onChange(of: route.pictureID) { _, _ in inspected = nil }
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
        if let url = try? picture.source(in: directory) {
            PhotoView(url: url, fill: fill)
        } else {
            Image(systemName: "photo").frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel(picture.name)
        }
    }
}
