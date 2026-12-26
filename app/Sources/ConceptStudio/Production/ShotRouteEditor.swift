import PrevisCore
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
    let takeVariant: H3VideoVariant
    let model: ShotRenderModel
    let outfits: [ProductionAsset]
    @Binding var wornOutfit: String?
    /// The selected pack's clips as this shot will send them.
    var clips: [ShotVideoReference] = []
    @State private var checkpoints: [String: [String]] = [:]
    /// Published runs of the linked adapter that aren't on this Mac.
    @State private var published: [TrainedModel] = []
    @State private var fetching: TrainedModel?
    @State private var builds: [ReferenceAssetRecord] = []

    private var asset: ProductionAsset? {
        project.assets.first { $0.slug == route.slug }
    }

    private var compatibleAdapters: [HubImportedAdapter] {
        asset?.hubAdapters.filter { $0.isCompatible(with: model) } ?? []
    }

    private var selectedImportedAdapter: HubImportedAdapter? {
        guard let id = route.importedAdapterID else { return nil }
        return asset?.hubAdapters.first { $0.id == id }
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
            if model == .ltx25 {
                Text(
                    "RefPacks require H3. Use an LTX-2.5 adapter or describe the asset in text."
                )
                .font(.callout).foregroundStyle(.secondary)
            }
            switch route.method {
            case .textOnly:
                Text("The name and asset description go into the shot prompt. Pictures stay in Cast & World.")
            case .refpack:
                refPackPicker.disabled(model != .h3)
                if model == .h3, asset?.role.usesClip == true { clipUse }
            case .adapter:
                adapterSettings
            }
            if asset?.role == .character {
                field("Wears", help: ShotStepHelp.wears, selection: $wornOutfit) {
                    Text("None").tag(nil as String?)
                    ForEach(outfits) { outfit in Text(outfit.title).tag(Optional(outfit.slug)) }
                }
            }
            Button("Open asset") {
                if session.flushShots() {
                    session.castSelection = asset?.id
                    session.selectCast()
                }
            }.buttonStyle(.link)
        }
        .sheet(item: $fetching) { trained in
            if case let .hub(repo) = trained.place {
                HubArtifactImportSheet(
                    session: session, project: project, start: .init(repo: repo, asset: asset?.id)
                ) { imported in
                    let adapter = imported.hubAdapters.last { $0.isCompatible(with: model) && $0.source.repo == repo }
                    if imported.slug == route.slug, let adapter { route.importedAdapterID = adapter.id }
                }
            }
        }
        .task(id: "\(route.method.rawValue)-\(model.rawValue)") {
            if route.method == .refpack, model == .h3 {
                builds = project.refPackBuilds(slug: route.slug)
                if route.buildID == nil, let latest = builds.first {
                    route = route.choosingRefPack(latest.buildDirectory.lastPathComponent)
                } else if route.strength != 1 {
                    route = route.selectingMethod(.refpack)
                }
            } else if route.method == .adapter {
                if let id = asset?.adapterID, let folder = try? session.adapterLibrary.resolve(id) {
                    checkpoints = ShotPlan.checkpoints(in: folder, model: model)
                    published = TrainedModel.published(in: folder, adapter: id, model: model)
                    if route.runID == nil, route.importedAdapterID == nil {
                        if let newest = ShotPlan.newestCheckpoint(in: folder, choices: checkpoints) {
                            route.runID = newest.run
                            route.checkpoint = newest.path
                        } else { route.importedAdapterID = compatibleAdapters.last?.id }
                    }
                } else if route.importedAdapterID == nil {
                    route.importedAdapterID = compatibleAdapters.last?.id
                }
            }
        }
    }

    private var methodPicker: some View {
        Picker("Method", selection: Binding(
            get: { route.method },
            set: { route = route.selectingMethod($0) }
        )) {
            ForEach(ShotRoute.Method.allCases, id: \.self) { method in
                if method != .textOnly || model == .ltx25 || route.method == .textOnly {
                    Text(method.title).tag(method)
                        .disabled(method == .refpack && model == .ltx25 || method == .textOnly && model == .h3)
                }
            }
        }.pickerStyle(.segmented).labelsHidden()
    }

    @ViewBuilder private var adapterSettings: some View {
        let adapters = compatibleAdapters
        let incompatible = selectedImportedAdapter.flatMap { $0.isCompatible(with: model) ? nil : $0 }
        if let incompatible {
            StudioNotice(
                model == .ltx25
                    ? "Selected adapter \(incompatible.name) is for H3 (\(incompatible.variant.title)). "
                    + "Choose an LTX-2.5 adapter or Text only before rendering."
                    : "Selected adapter \(incompatible.name) is for \(incompatible.variant.title). "
                    + "Choose an H3 adapter or RefPack before rendering.",
                symbol: "exclamationmark.triangle"
            )
            if adapters.isEmpty {
                Button("Use a retrieved \(model.title) checkpoint") { route.importedAdapterID = nil }
            }
        }
        if !adapters.isEmpty || route.importedAdapterID != nil {
            field("Adapter", help: ShotStepHelp.adapter, selection: $route.importedAdapterID) {
                Text(asset?.adapterID == nil ? "Choose an imported adapter" : "Retrieved training checkpoint")
                    .tag(nil as UUID?)
                ForEach(adapters) { adapter in
                    Text("\(adapter.name) · \(adapter.variant.title) · \(adapter.source.commit.prefix(7))")
                        .tag(Optional(adapter.id))
                }
                if let incompatible {
                    Text("\(incompatible.name) · \(incompatible.variant.title) (incompatible)")
                        .tag(Optional(incompatible.id)).disabled(true)
                } else if let id = route.importedAdapterID, !adapters.contains(where: { $0.id == id }) {
                    Text("Imported adapter missing").tag(Optional(id)).disabled(true)
                }
            }
        }
        if route.importedAdapterID == nil,
           adapters.isEmpty || asset?.adapterID != nil {
            trainingCheckpointSettings
        }
        if model == .h3, let warning = project.adapterVariantWarning(
            for: route, takeVariant: takeVariant, adapterFolder: session.adapterLibrary.resolve
        ) {
            StudioNotice(warning, symbol: "exclamationmark.triangle")
        }
        if session.advancedUser { strength }
    }

    @ViewBuilder private var trainingCheckpointSettings: some View {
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
        ForEach(published) { trained in
            if case let .hub(repo) = trained.place {
                Button("Get \(repo) from Hugging Face…") { fetching = trained }.buttonStyle(.link)
            }
        }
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
                    let label = record.receipt.hubSources?.first.map {
                        "\(($0.path as NSString).lastPathComponent) · \($0.commit.prefix(7))"
                    } ?? id
                    Text("\(label) (\(record.totalTokensRefPack) tok)").tag(Optional(id))
                }
            }
        }
    }

    @ViewBuilder private var clipUse: some View {
        field("Clip", help: ShotStepHelp.clipUse, selection: Binding(
            get: { route.videoUse ?? .movement }, set: { route.videoUse = $0 }
        )) {
            ForEach(ShotVideoReference.Use.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        ForEach(clips, id: \.label) { clip in
            Text(clip.summary).font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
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
