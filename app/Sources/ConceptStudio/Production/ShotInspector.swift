import ConceptCore
import PrevisCore
import SwiftUI

struct ShotInspector: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    @Binding var plan: ShotPlan
    @State private var advanced = false
    private static let graph = try? ShotPlan.graph()

    private static let preset = H3CockpitFieldAddress(node: "49", input: "preset")
    private static let sound = H3CockpitFieldAddress(node: "35", input: "soundscape")
    private static let music = H3CockpitFieldAddress(node: "35", input: "music")
    private static let keys: [H3CockpitGraph.Branch] = [.startFrame, .endFrame, .controlVideo]
    @State private var editing: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Who and where").font(.headline)
                Spacer()
                let unbound = project.assets.filter { asset in !plan.routes.contains { $0.slug == asset.slug } }
                if !unbound.isEmpty {
                    Menu("Add…") {
                        ForEach(unbound) { asset in
                            Button(asset.name) {
                                store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                                plan.routes.append(ShotRoute(slug: asset.slug, description: asset.description))
                            }
                        }
                    }.fixedSize().controlSize(.small)
                }
            }
            if plan.routes.isEmpty {
                Text("No cast or setting bound to this shot.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach($plan.routes) { $route in
                ShotRouteEditor(session: session, project: project, route: $route)
            }
            Divider()
            Text("Render").font(.headline)
            HStack(spacing: 2) {
                ForEach(ShotRecipe.allCases, id: \.self) { recipe in
                    let label = recipe == .clip ? "Clip · to 15 s" : "Long take · 15–60 s"
                    Button {
                        plan.recipeID = recipe
                    } label: {
                        Text(label).frame(maxWidth: .infinity)
                    }.buttonStyle(InkSegmentStyle(selected: plan.recipeID == recipe))
                }
            }.padding(2).background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 7))
            VStack(spacing: 0) {
                row("Length", "\(secondsText) s · \(FrameGrid.fps) fps") { lengthEditor }
                row("Frame", "\(shot.canvas.width) × \(shot.canvas.height)") { frameEditor }
                row("Takes per render", "\(plan.takeCount), \(plan.fixedSeed == nil ? "new seeds" : "fixed seed")") {
                    takeEditor
                }
                if let graph = Self.graph { graphRows(graph) }
                let adapters = plan.routes.filter { $0.method == .adapter }
                row("Adapter strength", adapters.map { $0.strength.formatted() }.joined(separator: ", ")) {
                    ForEach($plan.routes) { $route in
                        if route.method == .adapter {
                            TextField(route.slug, value: $route.strength, format: .number)
                        }
                    }
                }.disabled(adapters.isEmpty)
            }
            if let graph = Self.graph {
                let more = advancedFields(for: graph)
                DisclosureGroup("Advanced · \(more.count) more settings", isExpanded: $advanced) {
                    if advanced {
                        ForEach(more) { field in
                            ShotControlEditor(plan: $plan, graph: graph, field: field)
                        }
                    }
                }.font(.subheadline)
            }
            Text(priceBasis).font(.callout).foregroundStyle(InstantPrint.ink).padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 5))
        }
        .textFieldStyle(.roundedBorder)
    }

    private var secondsText: String {
        plan.duration(for: shot).formatted(.number.precision(.fractionLength(0 ... 2)))
    }

    private var lengthEditor: some View {
        VStack(alignment: .leading) {
            TextField("Seconds", value: Binding(get: { plan.duration(for: shot) }, set: { seconds in
                guard seconds.isFinite, seconds > 0, seconds <= 60 else { return }
                store.run(.setFrameCount(shot.id, ShotPlan.frameCount(seconds: seconds)))
                var updated = plan
                updated.requestedSeconds = seconds
                if !updated.recipeID.accepts(seconds: seconds) { updated.recipeID = .suggested(seconds: seconds) }
                plan = updated
            }), format: .number.precision(.fractionLength(0 ... 3)))
            Text("\(shot.frameCount) snapped frames · \(Double(shot.frameCount) / 24, specifier: "%.2f") s of movie")
                .font(.caption)
        }
    }

    private var frameEditor: some View {
        VStack(alignment: .leading) {
            Picker(
                "Stage canvas",
                selection: Binding(get: { shot.canvas }, set: { store.run(.setCanvas(shot.id, $0)) })
            ) {
                ForEach(canvasChoices, id: \.self) { canvas in
                    Text("\(canvas.width) × \(canvas.height) · \(Self.aspectTitle(canvas))").tag(canvas)
                }
            }
            if let graph = Self.graph { field(ShotPlan.megapixels, title: "Render resolution (MP)", graph: graph) }
        }
    }

    private var takeEditor: some View {
        VStack(alignment: .leading) {
            Stepper("Takes · \(plan.takeCount)", value: $plan.takeCount, in: ShotPlan.takeCountRange)
            Picker("Seed", selection: Binding(
                get: { plan.fixedSeed != nil },
                set: { plan.fixedSeed = $0 ? 42 : nil }
            )) {
                Text("New for each take").tag(false)
                Text("Fixed").tag(true)
            }
            if let seed = plan.fixedSeed {
                TextField(
                    "Fixed seed",
                    value: Binding(get: { seed }, set: { plan.fixedSeed = max(0, $0) }),
                    format: .number.grouping(.never)
                )
            }
        }
    }

    @ViewBuilder private func graphRows(_ graph: H3CockpitGraph) -> some View {
        let preset = graph.value(at: Self.preset, overrides: plan.overrides)?.stringValue ?? "Preset"
        let steps = graph.value(at: ShotPlan.steps, overrides: plan.overrides)?.intValue
        row("Speed", [preset, steps.map { "\($0) steps" }].compactMap(\.self).joined(separator: ", ")) {
            field(Self.preset, title: "Speed preset", graph: graph)
            field(ShotPlan.steps, title: "Generation steps", graph: graph)
        }
        let names = ["First", "Last", "Control video"]
        let keys = zip(Self.keys, names).filter { plan.branches.contains($0.0) }.map(\.1)
        row("Keys", keys.isEmpty ? "None" : keys.joined(separator: " and ")) {
            ForEach(ShotPlan.advancedFields.filter { field in
                Self.keys.contains { $0.rawValue == field.id }
            }) { field in
                ShotControlEditor(plan: $plan, graph: graph, field: field)
            }
        }
        let sound = [Self.sound, Self.music].compactMap { graph.value(at: $0, overrides: plan.overrides)?.stringValue }
            .filter { !$0.isEmpty }.joined(separator: ", ")
        row("Sound", sound.isEmpty ? "From shot prompt" : sound) {
            field(Self.sound, title: "Shared soundscape", graph: graph)
            field(Self.music, title: "Shared music", graph: graph)
        }
    }

    private func advancedFields(for graph: H3CockpitGraph) -> [H3CockpitField] {
        let visible = [Self.preset, Self.sound, Self.music]
        return ((ShotPlan.catalog?.fields.filter { $0.address == ShotPlan.sampler } ?? []) + ShotPlan.advancedFields)
            .filter { field in
                plan.isVisible(field, graph: graph) && !Self.keys.contains { $0.rawValue == field.id }
                    && field.address.map { !visible.contains($0) } != false
            }
    }

    private func row(_ title: String, _ value: String, @ViewBuilder editor: @escaping () -> some View) -> some View {
        Button { editing = title } label: {
            HStack {
                Text(title).foregroundStyle(.secondary)
                Spacer()
                Text(value.isEmpty ? "None" : value).lineLimit(1)
            }.contentShape(Rectangle()).padding(.vertical, 5)
        }
        .buttonStyle(.plain).font(.system(size: 12.5))
        .overlay(alignment: .bottom) { Divider() }
        .popover(isPresented: Binding(get: { editing == title }, set: { if !$0 { editing = nil } })) {
            VStack(alignment: .leading, spacing: 9) { editor() }.padding(14).frame(width: 285)
        }
    }

    private var priceBasis: String {
        let rental = session.compute.rental
        if let lease = rental.renderLease {
            let cap = rental.receipt?.protection.flatMap { policy in
                rental.receipt?.id == lease.id ? rental.effectiveSpendingLimit(for: lease.id, policy: policy) : nil
            } ?? lease.cap
            let estimate = ShotRenderEstimate.current(
                takes: takes,
                plan: plan,
                shot: shot,
                sceneRevision: scene.revision,
                rental: rental
            )
            let work = "\(plan.takeCount) \(plan.takeCount == 1 ? "take" : "takes") on the running pod"
            let timing = estimate.map { $0.description(for: work, sample: $0.samples == 1 ? "take" : "takes") }
                ?? "Render duration not measured."
            return timing + " Each take keeps the exact settings it was made with. "
                + "\(StudioMoney.perHour(lease.rate)) · approved ceiling \(StudioMoney.format(cap))."
        }
        let rates = rental.receipt?.stopped == true ? [rental.resumeOffer?.price].compactMap(\.self)
            : rental.inventory?.offers.map(\.price) ?? []
        return ShotRenderEstimate.coldBasis(rates: rates, requestedCap: rental.spendingLimit)
    }

    private var canvasChoices: [ShotCanvas] {
        let choices = [
            ShotCanvas(width: 1024, height: 576),
            .portrait9x16,
            ShotCanvas(width: 768, height: 768),
            ShotCanvas(width: 1024, height: 768),
            ShotCanvas(width: 768, height: 1024),
        ]
        return choices.contains(shot.canvas) ? choices : choices + [shot.canvas]
    }

    private static func aspectTitle(_ canvas: ShotCanvas) -> String {
        func gcd(_ a: Int, _ b: Int) -> Int {
            b == 0 ? a : gcd(b, a % b)
        }
        let divisor = max(1, gcd(canvas.width, canvas.height))
        return "\(canvas.width / divisor):\(canvas.height / divisor)"
    }

    @ViewBuilder private func field(
        _ address: H3CockpitFieldAddress,
        title: String,
        graph: H3CockpitGraph
    ) -> some View {
        if let field = ShotPlan.catalog?.fields.first(where: { $0.address == address }) {
            ShotControlEditor(plan: $plan, graph: graph, field: field, title: title)
        }
    }
}

struct ShotControlEditor: View {
    @Binding var plan: ShotPlan
    let graph: H3CockpitGraph
    let field: H3CockpitField
    var title: String?
    private var label: String {
        title ?? field.label
    }

    private var value: JSONValue? {
        plan.value(for: field, graph: graph)
    }

    var body: some View {
        Group {
            switch field.kind {
            case .branch, .toggle:
                Toggle(label, isOn: Binding(get: { value?.boolValue ?? false }, set: { save(.bool($0)) }))
            case .integer:
                LabeledContent(label) {
                    TextField(
                        label,
                        value: Binding(get: { value?.intValue ?? 0 }, set: { save(.int($0)) }),
                        format: .number.grouping(.never)
                    ).frame(maxWidth: 88)
                }
            case .decimal:
                LabeledContent(label) {
                    TextField(
                        label,
                        value: Binding(get: { value?.doubleValue ?? 0 }, set: { save(.double($0)) }),
                        format: .number.precision(.fractionLength(0 ... 5))
                    ).frame(maxWidth: 88)
                }
            case .choice:
                Picker(label, selection: string) {
                    let current = string.wrappedValue
                    let options = field.options ?? []
                    if !options.contains(current) { Text(current).tag(current) }
                    ForEach(options, id: \.self) { Text(field.optionTitle($0)).tag($0) }
                }
            default:
                VStack(alignment: .leading) {
                    Text(label).font(.callout)
                    TextField(label, text: string, axis: .vertical)
                }
            }
        }.help(field.help)
    }

    private var string: Binding<String> {
        Binding(get: { value?.stringValue ?? "" }, set: { save(.string($0)) })
    }

    private func save(_ value: JSONValue) {
        if let branch = H3CockpitGraph.Branch(rawValue: field.id) {
            if value.boolValue == true { plan.branches.insert(branch) } else { plan.branches.remove(branch) }
        } else if let address = field.address {
            if let number = value.doubleValue,
               !number.isFinite || field.minimum.map({ number < $0 }) == true || field.maximum
                   .map({ number > $0 }) == true {
                return
            }
            plan.controls[address.fieldID] = value
        }
    }
}
