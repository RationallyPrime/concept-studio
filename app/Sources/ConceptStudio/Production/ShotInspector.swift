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

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Who and where").font(.headline)
            if plan.routes.isEmpty {
                Text("No cast or setting bound to this shot.").font(.callout).foregroundStyle(.secondary)
            }
            ForEach($plan.routes) { $route in
                ShotRouteEditor(session: session, project: project, route: $route)
            }
            let unbound = project.assets.filter { asset in !plan.routes.contains { $0.slug == asset.slug } }
            if !unbound.isEmpty {
                Menu("Add cast or setting") {
                    ForEach(unbound) { asset in
                        Button(asset.name) {
                            store.run(.setShotReferenceAssets(shot.id, shot.referenceAssetSlugs + [asset.slug]))
                            plan.routes.append(ShotRoute(slug: asset.slug, description: asset.description))
                        }
                    }
                }
            }
            Divider()
            Text("Render").font(.headline)
            Picker("Recipe", selection: $plan.recipeID) {
                Text("Clip").tag(ShotRecipe.clip)
                Text("Long take").tag(ShotRecipe.longTake)
            }.pickerStyle(.segmented).labelsHidden()
            Text("Clip up to 15 s · Long take 15–60 s").font(.caption).foregroundStyle(.secondary)
            LabeledContent("Duration (s)") {
                TextField("Seconds", value: Binding(get: { plan.duration(for: shot) }, set: { seconds in
                    guard seconds.isFinite, seconds > 0, seconds <= 60 else { return }
                    store.run(.setFrameCount(shot.id, ShotPlan.frameCount(seconds: seconds)))
                    var updated = plan
                    updated.requestedSeconds = seconds
                    if !updated.recipeID.accepts(seconds: seconds) { updated.recipeID = .suggested(seconds: seconds) }
                    plan = updated
                }), format: .number.precision(.fractionLength(0 ... 3))).frame(width: 70)
            }
            Text("\(shot.frameCount) snapped frames · \(Double(shot.frameCount) / 24, specifier: "%.2f") s of movie")
                .font(.caption).monospacedDigit()
            Picker(
                "Aspect ratio",
                selection: Binding(get: { shot.canvas }, set: { store.run(.setCanvas(shot.id, $0)) })
            ) {
                ForEach(canvasChoices, id: \.self) { canvas in
                    Text(Self.aspectTitle(canvas)).tag(canvas)
                }
            }
            if let graph = Self.graph {
                field(ShotPlan.megapixels, title: "Resolution (MP)", graph: graph)
            }
            Stepper("Number of takes · \(plan.takeCount)", value: $plan.takeCount, in: ShotPlan.takeCountRange)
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
            if let graph = Self.graph {
                field(ShotPlan.steps, title: "Generation steps", graph: graph)
                field(ShotPlan.sampler, title: "Sampler", graph: graph)
                DisclosureGroup("Advanced", isExpanded: $advanced) {
                    if advanced {
                        ForEach(ShotPlan.advancedFields.filter { plan.isVisible($0, graph: graph) }) { field in
                            ShotControlEditor(plan: $plan, graph: graph, field: field)
                        }
                    }
                }
            }
            Divider()
            Text(priceBasis).font(.callout)
        }
        .textFieldStyle(.roundedBorder)
    }

    private var priceBasis: String {
        let rental = session.compute.rental
        if let lease = rental.renderLease {
            let cap = rental.receipt?.protection.flatMap { policy in
                rental.receipt?.id == lease.id ? rental.effectiveSpendingLimit(for: lease.id, policy: policy) : nil
            } ?? lease.cap
            let timing = ShotRenderEstimate.current(
                takes: takes,
                plan: plan,
                shot: shot,
                sceneRevision: scene.revision,
                rental: rental
            )?.description ?? "Render duration not measured."
            return "\(StudioMoney.perHour(lease.rate)) · approved ceiling \(StudioMoney.format(cap)). "
                + timing + " Startup, idle time and storage appear in Compute."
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
