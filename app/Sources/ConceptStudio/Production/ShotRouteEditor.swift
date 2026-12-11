import ShotsMedia
import SwiftUI

extension ShotRoute {
    /// RefPacks always run at native strength.
    func choosingRefPack(_ buildID: String) -> ShotRoute {
        var updated = self
        updated.method = .refpack
        updated.buildID = buildID
        updated.strength = 1
        return updated
    }

    /// Entering RefPack mode always resets any prior adapter strength back to native strength (1).
    func selectingMethod(_ method: Method) -> ShotRoute {
        var updated = self
        updated.method = method
        if method == .refpack { updated.strength = 1 }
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
    @State private var builds: [ReferenceAssetRecord] = []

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
            case .refpack:
                refPackPicker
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
            if route.method == .refpack {
                builds = project.refPackBuilds(slug: route.slug)
                if route.buildID == nil, let latest = builds.first {
                    route = route.choosingRefPack(latest.buildDirectory.lastPathComponent)
                } else if route.strength != 1 {
                    route = route.selectingMethod(.refpack)
                }
            } else if route.method == .adapter, let id = asset?.adapterID,
                      let folder = try? session.adapterLibrary.resolve(id) {
                checkpoints = ShotPlan.checkpoints(in: folder)
            }
        }
    }

    private var methodPicker: some View {
        Picker("Method", selection: Binding(
            get: { route.method },
            set: { route = route.selectingMethod($0) }
        )) {
            ForEach(ShotRoute.Method.allCases, id: \.self) { method in
                Text(method.title).tag(method)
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

    @ViewBuilder private var refPackPicker: some View {
        let buildIDs = builds.map(\.buildDirectory.lastPathComponent)
        if builds.isEmpty {
            Text("No RefPack built yet. Open this asset in Cast & World to build one.")
                .font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            field("RefPack", help: ShotStepHelp.referencePack, selection: Binding(
                get: { route.buildID ?? buildIDs.first },
                set: { selected in
                    if let selected { route = route.choosingRefPack(selected) }
                }
            )) {
                if let current = route.buildID, !buildIDs.contains(current) {
                    Text(current).tag(Optional(current)).disabled(true)
                }
                ForEach(builds, id: \.buildDirectory) { record in
                    let id = record.buildDirectory.lastPathComponent
                    Text("\(id) (\(record.totalTokensRefPack) tok)").tag(Optional(id))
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
