import SwiftUI

enum ReferenceChoice: Hashable {
    case picture(UUID), build(String), set(String)
}

extension ShotRoute {
    /// Reference strength is not shown, so every newly chosen reference starts at full strength.
    /// Choosing the build already in use keeps its saved strength when that strength is valid.
    func choosing(_ choice: ReferenceChoice) -> ShotRoute {
        var updated = self
        updated.setPath = nil
        updated.buildID = nil
        updated.pictureID = nil
        switch choice {
        case let .picture(id):
            updated.pictureID = id
            updated.strength = 1
        case let .build(build):
            if build != buildID || !(0 ... 1).contains(strength) { updated.strength = 1 }
            updated.buildID = build
        case let .set(path):
            updated.setPath = path
            updated.strength = 1
        }
        return updated
    }
}

struct ShotRouteEditor: View {
    let session: StudioSession
    let project: ProductionProject
    @Binding var route: ShotRoute
    let outfits: [ProductionAsset]
    @Binding var wornOutfit: String?
    @State private var checkpoints: [String: [String]] = [:]
    @State private var builds: [String] = []
    @State private var sets: [(path: String, name: String)] = []

    private var asset: ProductionAsset? {
        project.assets.first { $0.slug == route.slug }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 5) {
                    Text("Method").font(.callout.weight(.semibold))
                    ShotInfo(ShotStepHelp.method)
                }
                ViewThatFits(in: .horizontal) {
                    methodPicker.controlSize(.regular)
                    methodPicker.controlSize(.small)
                    methodPicker.controlSize(.mini)
                }
            }
            switch route.method {
            case .text: TextField("Description for the prompt", text: $route.description, axis: .vertical)
            case .reference:
                referencePicker
            case .adapter:
                adapterSettings
            }
            if asset?.role == .character {
                field("Wears", help: ShotStepHelp.wears, selection: $wornOutfit) {
                    Text("None").tag(nil as String?)
                    ForEach(outfits) { outfit in Text(outfit.name).tag(Optional(outfit.slug)) }
                }
            }
            Button("Open asset") {
                if session.flushShots() {
                    session.castSelection = asset?.id
                    session.selectCast()
                }
            }.buttonStyle(.link)
        }
        .task(id: route.method) {
            if route.method == .reference {
                builds = project.referenceBuilds(slug: route.slug).map(\.buildDirectory.lastPathComponent)
                sets = project.referenceSets().compactMap { set in
                    guard let path = try? ComputeJobRequest.relative(set.url, within: project.directory) else {
                        return nil
                    }
                    return (path, set.slug)
                }
            } else if route.method == .adapter, let id = asset?.adapterID,
                      let folder = try? session.adapterLibrary.resolve(id) {
                checkpoints = ShotPlan.checkpoints(in: folder)
            }
        }
    }

    private var methodPicker: some View {
        Picker("Method", selection: $route.method) {
            ForEach(ShotRoute.Method.allCases, id: \.self) { method in
                Text(method.rawValue.capitalized).tag(method)
            }
        }.pickerStyle(.segmented).labelsHidden()
    }

    @ViewBuilder private var adapterSettings: some View {
        field("Run", help: ShotStepHelp.adapter, selection: Binding(get: { route.runID }, set: { run in
            var updated = route
            updated.runID = run
            updated.checkpoint = nil
            route = updated
        })) {
            Text("Choose a retrieved run").tag(nil as String?)
            if let run = route.runID, checkpoints[run] == nil {
                Text(run).tag(Optional(run)).disabled(true)
            }
            ForEach(checkpoints.keys.sorted(), id: \.self) { Text($0).tag(Optional($0)) }
        }
        field("Checkpoint", selection: $route.checkpoint) {
            Text("Choose a checkpoint").tag(nil as String?)
            let weights = checkpoints[route.runID ?? ""] ?? []
            if let weight = route.checkpoint, !weights.contains(weight) {
                Text(ShotRoute.checkpointTitle(weight)).tag(Optional(weight)).disabled(true)
            }
            let titles = weights.map(ShotRoute.checkpointTitle)
            ForEach(weights.indices, id: \.self) { index in
                let title = titles[index]
                let unique = titles.filter { $0 == title }.count == 1
                Text(unique ? title : "\(title) (\(index + 1))").tag(Optional(weights[index]))
            }
        }
        if session.advancedUser { strength }
        if let adapter = asset?.adapterID {
            Button("Open training run") { session.openAdapter(adapter) }.buttonStyle(.link)
        }
    }

    private var strength: some View {
        LabeledContent("Strength") {
            TextField("Influence", value: $route.strength, format: .number).frame(width: 64)
        }
    }

    private var referenceChoice: Binding<ReferenceChoice?> {
        Binding(get: {
            if let path = route.setPath { return .set(path) }
            if let build = route.buildID { return .build(build) }
            return asset?.pictures.first { $0.id == route.pictureID }.map { .picture($0.id) }
        }, set: { choice in
            if let choice { route = route.choosing(choice) }
        })
    }

    private var referencePicker: some View {
        field("Reference pack", help: ShotStepHelp.referencePack, selection: referenceChoice) {
            Text("Choose a reference").tag(nil as ReferenceChoice?).disabled(true)
            if let path = route.setPath, !sets.contains(where: { $0.path == path }) {
                Text((path as NSString).lastPathComponent).tag(ReferenceChoice.set(path)).disabled(true)
            } else if let build = route.buildID, !builds.contains(build) {
                Text(build).tag(ReferenceChoice.build(build)).disabled(true)
            }
            if let pictures = asset?.pictures, !pictures.isEmpty {
                Section("Pictures") {
                    ForEach(pictures) { picture in Text(picture.name).tag(ReferenceChoice.picture(picture.id)) }
                }
            }
            if !builds.isEmpty {
                Section("Builds") {
                    ForEach(builds, id: \.self) { Text($0).tag(ReferenceChoice.build($0)) }
                }
            }
            if !sets.isEmpty {
                Section("Sets") {
                    ForEach(sets, id: \.path) { set in Text(set.name).tag(ReferenceChoice.set(set.path)) }
                }
            }
        }
    }

    private func field(
        _ title: String, help: String? = nil, selection: Binding<some Hashable>, @ViewBuilder choices: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 5) {
                Text(title).font(.callout.weight(.semibold))
                if let help { ShotInfo(help) }
            }
            Picker(title, selection: selection, content: choices)
                .labelsHidden().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}
