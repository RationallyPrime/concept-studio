import SwiftUI

struct ShotRouteEditor: View {
    let session: StudioSession
    let project: ProductionProject
    @Binding var route: ShotRoute
    @State private var editing = false
    @State private var checkpoints: [String: [String]] = [:]
    @State private var builds: [String] = []
    @State private var sets: [String] = []

    private var asset: ProductionAsset? {
        project.assets.first { $0.slug == route.slug }
    }

    var body: some View {
        HStack(spacing: 8) {
            let picture = asset?.pictures.first { $0.id == route.pictureID } ?? asset?.pictures.first
            if let url = try? picture?.source(in: project.directory) {
                PhotoView(url: url, fill: true).frame(width: 30, height: 30).clipped()
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(asset?.name ?? route.slug).font(.system(size: 13, weight: .semibold)).lineLimit(1)
                Text(detail).font(.system(size: 11.5)).foregroundStyle(.secondary).lineLimit(2)
            }
            Spacer(minLength: 4)
            Button { editing = true } label: {
                HStack(spacing: 3) {
                    Text(route.method == .text ? "Text only" : route.method.rawValue.capitalized)
                    Image(systemName: "chevron.down").font(.caption2)
                }
            }.controlSize(.small)
                .popover(isPresented: $editing) { controls.padding(14).frame(width: 300) }
        }
    }

    private var detail: String {
        let kind = asset?.role.rawValue ?? ""
        let source: String = switch route.method {
        case .text: route.description
        case .adapter: [route.runID, route.checkpoint.map { ($0 as NSString).lastPathComponent }]
            .compactMap(\.self).joined(separator: ", ")
        case .reference: route.setPath.map { ($0 as NSString).lastPathComponent } ?? route.buildID
            ?? asset?.pictures.first { $0.id == route.pictureID }?.name ?? ""
        }
        return [kind, source].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(asset?.name ?? route.slug).font(.subheadline.bold())
                Spacer()
                Button("Open asset") {
                    if session.flushShots() {
                        session.castSelection = asset?.id
                        session.selectCast()
                    }
                }.controlSize(.small)
            }
            Picker("Method", selection: $route.method) {
                Text("Text only").tag(ShotRoute.Method.text)
                Text("Reference").tag(ShotRoute.Method.reference)
                Text("Adapter").tag(ShotRoute.Method.adapter)
            }.labelsHidden()
            switch route.method {
            case .text: TextField("Description for the prompt", text: $route.description, axis: .vertical)
            case .reference:
                referenceMenu
                strength.disabled(route.pictureID != nil || route.setPath != nil)
            case .adapter:
                Picker("Run", selection: Binding(get: { route.runID }, set: { run in
                    route.runID = run
                    route.checkpoint = nil
                })) {
                    Text("Choose a retrieved run").tag(nil as String?)
                    ForEach(checkpoints.keys.sorted(), id: \.self) { Text($0).tag(Optional($0)) }
                }
                Picker("Weight", selection: $route.checkpoint) {
                    Text("Choose a checkpoint").tag(nil as String?)
                    ForEach(checkpoints[route.runID ?? ""] ?? [], id: \.self) { Text($0).tag(Optional($0)) }
                }
                if let adapter = asset?.adapterID {
                    Button("Open training run") { session.openAdapter(adapter) }
                }
                strength
            }
        }
        .task(id: route.method) {
            if route.method == .reference {
                builds = project.referenceBuilds(slug: route.slug).map(\.buildDirectory.lastPathComponent)
                sets = project.referenceSets().compactMap { try? ComputeJobRequest.relative(
                    $0.url,
                    within: project.directory
                ) }
            } else if route.method == .adapter, let id = asset?.adapterID,
                      let folder = try? session.adapterLibrary.resolve(id) {
                checkpoints = ShotPlan.checkpoints(in: folder)
            }
        }
    }

    private var strength: some View {
        LabeledContent("Strength") {
            TextField("Influence", value: $route.strength, format: .number).frame(width: 64)
        }
    }

    private var referenceMenu: some View {
        Menu {
            ForEach(asset?.pictures ?? []) { picture in
                Button(picture.name) {
                    var updated = route
                    updated.setPath = nil
                    updated.buildID = nil
                    updated.pictureID = picture.id
                    updated.strength = 1
                    route = updated
                }
            }
            ForEach(builds, id: \.self) { build in
                Button("RefMod · " + build) {
                    var updated = route
                    updated.pictureID = nil
                    updated.setPath = nil
                    updated.buildID = build
                    route = updated
                }
            }
            ForEach(sets, id: \.self) { path in
                Button("RefPack · " + (path as NSString).lastPathComponent) {
                    var updated = route
                    updated.pictureID = nil
                    updated.buildID = nil
                    updated.setPath = path
                    updated.strength = 1
                    route = updated
                }
            }
        } label: {
            Text(route.setPath.map { ($0 as NSString).lastPathComponent } ?? route.buildID ?? asset?.pictures
                .first { $0.id == route.pictureID }?
                .name ?? "Choose a picture or build")
        }
    }
}
