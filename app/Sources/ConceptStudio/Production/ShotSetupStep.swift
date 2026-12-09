import ConceptCore
import PrevisCore
import SwiftUI

struct ShotSetupStep: View {
    let session: StudioSession
    let project: ProductionProject
    let store: ShotsStore
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    @Binding var plan: ShotPlan
    @State private var triggers: [String] = []
    @State private var proposedName = ""
    @FocusState private var editingName: Bool

    private var bound: [ProductionAsset] {
        project.assets.filter { asset in plan.routes.contains { $0.slug == asset.slug } }
    }

    var body: some View {
        ShotStepColumns {
            ShotColumnHeading("Production")
            Text("Shot name").font(.callout.weight(.semibold))
            TextField("Shot name", text: $proposedName)
                .disabled(store.isReadOnly)
                .focused($editingName)
                .onSubmit { commitName() }
                .onChange(of: editingName) { wasEditing, editing in
                    if wasEditing, !editing { commitName() }
                }
                .onChange(of: shot.name, initial: true) { _, name in proposedName = name }
            if session.advancedUser { ShotAdvancedControls(section: .production, plan: $plan) }
        } center: {
            ShotColumnHeading("Creative Direction")
            creativeDirection
        } right: {
            ShotColumnHeading("Generation")
            generation
            if session.advancedUser { ShotAdvancedControls(section: .generation, plan: $plan) }
            Text(priceBasis).font(.callout).foregroundStyle(.secondary)
        }
        .textFieldStyle(.roundedBorder)
        .task(id: bound.compactMap(\.adapterID)) {
            triggers = bound.compactMap(\.adapterID).flatMap { (try? session.adapterLibrary.triggers(for: $0)) ?? [] }
        }
    }

    private func commitName() {
        let name = proposedName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != shot.name, !store.isReadOnly else { proposedName = shot.name; return }
        store.run(.renameShot(shot.id, name: name))
    }

    @ViewBuilder private var creativeDirection: some View {
        VStack(alignment: .leading, spacing: 5) {
            Text("Style").font(.callout.weight(.semibold))
            Menu {
                ForEach(ShotStyle.allCases, id: \.self) { style in
                    Button {
                        plan.stylePreset = style
                    } label: {
                        if style == plan.stylePreset {
                            Label(style.rawValue, systemImage: "checkmark")
                        } else { Text(style.rawValue) }
                    }
                }
            } label: {
                HStack {
                    Text(styleTitle).lineLimit(1)
                    Spacer(minLength: 4)
                    Image(systemName: "chevron.down").imageScale(.small)
                }
                .padding(.horizontal, 9)
                .frame(height: 27)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
                .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .frame(maxWidth: 230, alignment: .leading)
            .disabled(store.isReadOnly)
            .accessibilityLabel("Style")
            .accessibilityValue(styleTitle)
        }
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Shot").font(.callout.weight(.semibold))
                Spacer()
                if !store.isReadOnly, plan.writtenShot != nil, let draft = shot.prompt, !draft.text.isEmpty {
                    Button("Use Blockout draft") { plan.writtenShot = nil }
                        .buttonStyle(.link).font(.caption)
                }
            }
            ShotWritingEditor(
                title: "Shot",
                text: Binding(get: { plan.shotText(for: shot) }, set: { plan.writtenShot = $0 }),
                readOnly: store.isReadOnly, names: bound.map(\.name), triggers: triggers
            )
            .field(height: 174)
        }
        let audioLayout = session.advancedUser
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        audioLayout {
            audioField("Soundscape", input: "soundscape")
            audioField("Music", input: "music")
        }
    }

    private var styleTitle: String {
        if let preset = plan.stylePreset { return preset.rawValue }
        let saved = plan.controls[ShotPlan.style.fieldID]?.stringValue ?? ""
        return saved.isEmpty ? "Choose style" : saved
    }

    private func audioField(_ title: String, input: String) -> some View {
        let address = H3CockpitFieldAddress(node: "35", input: input)
        let text = Binding(get: {
            ShotAdvancedControls.graph?.value(at: address, overrides: plan.overrides)?.stringValue ?? ""
        }, set: { plan.controls[address.fieldID] = .string($0) })
        return VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
            ShotWritingEditor(title: title, text: text, readOnly: store.isReadOnly)
                .field(height: session.advancedUser ? 88 : 58)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var generation: some View {
        Text("Aspect Ratio").font(.callout.weight(.semibold))
        Picker("Aspect Ratio", selection: Binding(get: { shot.canvas }, set: { store.run(.setCanvas(shot.id, $0)) })) {
            ForEach(canvasChoices, id: \.self) { canvas in
                Text("\(canvas.width) × \(canvas.height) · \(Self.aspectTitle(canvas))").tag(canvas)
            }
        }.labelsHidden()
        field(ShotPlan.megapixels, title: "Megapixels")
        Text("Recipe").font(.callout.weight(.semibold))
        Picker("Recipe", selection: $plan.recipeID) {
            ForEach(ShotRecipe.allCases, id: \.self) { recipe in
                Text(recipe == .clip ? "Clip · to 15 s" : "Long take · 15–60 s").tag(recipe)
            }
        }.labelsHidden()
        LabeledContent("Duration") {
            TextField("Seconds", value: Binding(get: { plan.duration(for: shot) }, set: { seconds in
                guard seconds.isFinite, seconds > 0, seconds <= 60 else { return }
                store.run(.setFrameCount(shot.id, ShotPlan.frameCount(seconds: seconds)))
                var updated = plan
                updated.requestedSeconds = seconds
                if !updated.recipeID.accepts(seconds: seconds) { updated.recipeID = .suggested(seconds: seconds) }
                plan = updated
            }), format: .number.precision(.fractionLength(0 ... 3)))
            Text("s")
        }
        let movieSeconds = Double(shot.frameCount) / Double(FrameGrid.fps)
        Text("\(shot.frameCount) snapped frames · \(FrameGrid.fps) fps · \(movieSeconds, specifier: "%.2f") s of movie")
            .font(.caption).foregroundStyle(.secondary)
        field(.init(node: "49", input: "preset"), title: "Speed")
        field(ShotPlan.steps, title: "Generation steps")
        Divider()
        Stepper("Takes per render · \(plan.takeCount)", value: $plan.takeCount, in: ShotPlan.takeCountRange)
        Text("Seed").font(.callout.weight(.semibold))
        Picker("Seed", selection: Binding(
            get: { plan.fixedSeed != nil }, set: { plan.fixedSeed = $0 ? 42 : nil }
        )) {
            Text("New for each take").tag(false)
            Text("Fixed").tag(true)
        }.labelsHidden()
        if let seed = plan.fixedSeed {
            TextField(
                "Fixed seed",
                value: Binding(get: { seed }, set: { plan.fixedSeed = max(0, $0) }),
                format: .number.grouping(.never)
            )
        }
    }

    @ViewBuilder private func field(
        _ address: H3CockpitFieldAddress, title: String
    ) -> some View {
        if let graph = ShotAdvancedControls.graph,
           let field = ShotPlan.catalog?.fields.first(where: { $0.address == address }) {
            ShotControlEditor(plan: $plan, graph: graph, field: field, title: title)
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
            return timing + " "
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
}
