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
        ShotStepColumns {
            ShotColumnHeading("In this shot")
            routes
            let unbound = project.assets.filter { asset in !plan.routes.contains { $0.slug == asset.slug } }
            if !unbound.isEmpty {
                Divider()
                Menu("Add from Cast & World") {
                    ForEach(unbound) { asset in
                        Button(asset.name) {
                            store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                            plan.routes.append(ShotRoute(slug: asset.slug, description: asset.description))
                            selected = asset.slug
                        }
                    }
                }
            }
        } center: {
            if let selectedIndex {
                let route = plan.routes[selectedIndex]
                let asset = project.assets.first { $0.slug == route.slug }
                ShotColumnHeading(asset?.name ?? route.slug)
                if let asset {
                    ShotCastPictures(asset: asset, directory: project.directory, reference: route.pictureID)
                        .id(asset.id)
                }
            } else {
                ShotColumnHeading("Pictures")
            }
        } right: {
            ShotColumnHeading("Use")
            if let selectedIndex {
                ShotRouteEditor(session: session, project: project, route: $plan.routes[selectedIndex])
                    .id(plan.routes[selectedIndex].id)
            }
            if session.advancedUser {
                ShotAdvancedControls(section: .references, plan: $plan)
            }
        }.textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private var routes: some View {
        let groups = Dictionary(grouping: plan.routes) { route in
            GroupTitle(project.assets.first { $0.slug == route.slug }?.role)
        }
        // Keep the project’s shot bindings in their stored order within each role.
        ForEach(GroupTitle.allCases.filter { groups[$0] != nil }, id: \.self) { group in
            Text(group.rawValue).font(.callout.weight(.semibold))
            ForEach(groups[group] ?? []) { route in
                let asset = project.assets.first { $0.slug == route.slug }
                let picture = asset?.pictures.first { $0.id == route.pictureID } ?? asset?.pictures.first
                let current = selectedIndex.map { plan.routes[$0].id == route.id } ?? false
                Button { selected = route.id } label: {
                    HStack(spacing: 7) {
                        if let url = try? picture?.source(in: project.directory) {
                            PhotoView(url: url, fill: true).frame(width: 30, height: 30).clipped()
                        }
                        Text(asset?.name ?? route.slug).font(.callout.weight(.semibold)).lineLimit(2)
                        Spacer(minLength: 2)
                        Text(route.method.rawValue.capitalized).font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(6).frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        current ? StudioStyle.accent.opacity(0.14) : .clear,
                        in: RoundedRectangle(cornerRadius: 4)
                    )
                    .contentShape(Rectangle())
                }.buttonStyle(.plain).accessibilityAddTraits(current ? .isSelected : [])
            }
        }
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
    let reference: UUID?
    @State private var inspected: UUID?

    private var selected: ProductionPicture? {
        asset.pictures.first { $0.id == (inspected ?? reference) } ?? asset.pictures.first
    }

    var body: some View {
        let count = asset.pictures.count
        Text("\(asset.role.displayName) · \(count) \(count == 1 ? "picture" : "pictures")")
            .font(.callout).foregroundStyle(.secondary)
        if let selected {
            PrintPanel(padding: 6) {
                VStack(alignment: .leading, spacing: 7) {
                    image(selected, fill: false).aspectRatio(4 / 3, contentMode: .fit)
                    HStack(spacing: 0) {
                        ForEach(asset.pictures) { picture in
                            Button { inspected = picture.id } label: {
                                image(picture, fill: true).aspectRatio(1, contentMode: .fit).clipped()
                                    .overlay {
                                        if picture.id == selected.id {
                                            Rectangle().strokeBorder(InstantPrint.developer, lineWidth: 2)
                                        }
                                    }
                            }
                            .buttonStyle(.plain)
                            .padding(1)
                            .frame(maxWidth: 80)
                            .accessibilityLabel(picture.name)
                            .accessibilityAddTraits(picture.id == selected.id ? .isSelected : [])
                        }
                    }
                }
            }
            .onChange(of: reference) { _, _ in inspected = nil }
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
