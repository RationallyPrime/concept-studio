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
    /// For a larger step. It throws what setting `plan` only shows, so the whole step is dropped.
    let savePlan: (ShotPlan) throws -> Void
    let requirements: ShotRequirements
    let changeFrame: (ShotAspect?, Double?) -> Void
    @State private var triggers: [String] = []
    @State private var proposedName = ""
    @State private var ltxPromptTask: Task<Void, Never>?
    @State private var ltxPromptRequestID: UUID?
    @State private var shotTextRewriter = ShotWritingRewriter()
    @FocusState private var editingName: Bool

    private var bound: [ProductionAsset] {
        project.assets.filter { asset in plan.routes.contains { $0.slug == asset.slug } }
    }

    private var selectedAdapters: [ProductionAsset] {
        project.assets.filter { asset in
            plan.routes.contains { $0.slug == asset.slug && $0.method == .adapter && $0.importedAdapterID == nil }
        }
    }

    private var importedTriggers: [String] {
        plan.routes.compactMap { route in
            guard route.method == .adapter, let id = route.importedAdapterID else { return nil }
            return project.assets.first { $0.slug == route.slug }?.hubAdapters
                .first { $0.id == id && $0.isCompatible(with: AdapterModel(shot.model)) }?.trigger
        }.filter { !$0.isEmpty }
    }

    var body: some View {
        ShotStepColumns {
            ShotColumnHeading("Production", help: ShotStepHelp.production)
            if session.advancedUser {
                productionPicker
                runFields.disabled(store.isReadOnly)
            } else {
                Text(project.name).foregroundStyle(.secondary)
            }
            if plan.recipe(for: shot) == .longTake {
                Button("Make a \(Int(TakeDraft.testSeconds))s screen test draft") {
                    session.makeScreenTest(for: shot.id, plan: plan)
                }.disabled(store.isReadOnly)
                if session.advancedUser, let small = ShotFrame(shot: shot, plan: plan).smallerScreenTest {
                    let pixels = "\(small.pixels.width) × \(small.pixels.height)"
                    Button("Make a \(Int(TakeDraft.testSeconds))s test at \(pixels)") {
                        session.makeScreenTest(for: shot.id, plan: plan, frame: small.choice)
                    }.disabled(store.isReadOnly)
                }
                Text("Adds a separate shot with this cast, wardrobe, location and text. Leaves out dialogue tracks, "
                    + "guides, the previous shot and closing frame. Review before rendering.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("Shot name").font(.callout.weight(.semibold))
            TextField("Shot name", text: $proposedName)
                .disabled(store.isReadOnly)
                .focused($editingName)
                .onSubmit { commitName() }
                .onChange(of: editingName) { wasEditing, editing in
                    if wasEditing, !editing { commitName() }
                }
                .onChange(of: shot.name, initial: true) { _, name in proposedName = name }
            if session.advancedUser {
                ShotAdvancedControls(section: .production, plan: $plan).disabled(store.isReadOnly)
            } else {
                generation.disabled(store.isReadOnly)
            }
        } center: {
            ShotColumnHeading("Creative Direction", help: ShotStepHelp.direction)
            creativeDirection
        } right: {
            ShotColumnHeading("Generation", help: ShotStepHelp.generation)
            if session.advancedUser {
                shotPicker.disabled(store.isReadOnly)
            } else if shot.model != .h3 {
                Text(shot.model.title).help("Turn on Advanced to change the model for this shot.")
            }
            if shot.model == .h3 {
                Picker(plan.usesSolar ? "Full scene" : "Serverless quality", selection: Binding(
                    get: { plan.serverlessQuality ?? .automatic },
                    set: { plan.serverlessQuality = $0 }
                )) {
                    Text(plan.usesSolar ? "Lower cost" : "Automatic").tag(ShotPlan.ServerlessQuality.automatic)
                    Text(plan.usesSolar ? "Faster" : "Maximum quality").tag(ShotPlan.ServerlessQuality.maximum)
                }
                .disabled(store.isReadOnly)
                Text(plan.usesSolar
                    ? "Both use the same model. The RTX 5090 costs less. The RTX PRO 6000 renders faster."
                    : plan.serverlessQuality == .maximum
                    ? "Use the RTX PRO 6000 with higher precision."
                    : "Use the lower-cost RTX 5090 when the shot fits. Other shots use the RTX PRO 6000.")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            ShotRequirementsView(
                session: session, project: project, shot: shot, plan: plan, requirements: requirements
            )
            if shot.model == .ltx25 {
                if session.advancedUser {
                    Text("Long takes, Speed presets, FETA and negative guidance use H3 nodes. LTX uses a fixed recipe.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                LTXRenderAccess()
            }
            if session.advancedUser {
                generation.disabled(store.isReadOnly)
                speed.disabled(shot.model == .ltx25)
                if shot.model == .h3 {
                    ShotSpeedAdvice(
                        plan: plan, native: NativeH3Shot(shot: shot, plan: plan, project: project) != nil
                    )
                }
            }
            // A draft stays visible outside Advanced, because it changes what Render sends.
            if shot.model == .ltx25, session.advancedUser || plan.ltxDraftOnly == true {
                LTXDraftSwitch(shot: shot, plan: $plan).disabled(store.isReadOnly)
            }
            if session.advancedUser {
                advancedGeneration.disabled(store.isReadOnly)
                if shot.model == .ltx25 {
                    LTXIngredientsButton(
                        session: session, project: project, scene: scene, shot: shot, plan: $plan
                    ).disabled(store.isReadOnly)
                }
            }
            if !session.demoMode {
                Text("Review the price before you send the shot. You can rehearse in Blockout without renting a GPU.")
                    .font(.callout).foregroundStyle(.secondary)
            }
            if plan.recipe(for: shot) == .longTake, session.advancedUser || plan.h3BeatStarts != nil {
                ShotBeatTiming(shot: shot, plan: $plan, advanced: session.advancedUser).disabled(store.isReadOnly)
            }
            LongTakeCoverageView(
                project: project, scene: scene, shot: shot, plan: plan, takes: takes,
                builds: session.compute.jobs.records.filter { $0.kind == .referenceBuild && $0.state == .done }
                    .map(\.id)
            )
        }
        .textFieldStyle(.roundedBorder)
        .task(id: selectedAdapters.compactMap(\.adapterID)) {
            triggers = selectedAdapters.compactMap(\.adapterID).flatMap {
                (try? session.adapterLibrary.triggers(for: $0)) ?? []
            }
        }
        .onDisappear { cancelLTXPromptWrite() }
        .onChange(of: shot.id) { _, _ in cancelLTXPromptWrite() }
    }

    private var runFields: some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 5) {
                Text("Run Name").font(.callout.weight(.semibold))
                TextField(
                    "Run Name",
                    text: Binding(get: { plan.runName ?? "" }, set: { plan.runName = $0 }),
                    prompt: Text("Named automatically")
                )
            }
            VStack(alignment: .leading, spacing: 5) {
                Text("Run Number").font(.callout.weight(.semibold))
                let number = Binding(
                    get: { plan.runNumber(after: takes) },
                    set: { plan.setRunNumber($0, after: takes) }
                )
                HStack(spacing: 4) {
                    TextField("Run Number", value: number, format: .number.grouping(.never))
                        .textFieldStyle(.plain)
                    Stepper("Run Number", value: number, in: 1 ... Int.max).labelsHidden()
                }
                .padding(.horizontal, 7).padding(.vertical, 3)
                .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
                .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.separator) }
            }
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
            dropdown("Style", current: styleTitle, options: ShotStyle.allCases.map(\.rawValue)) { title in
                plan.stylePreset = ShotStyle(rawValue: title)
            }
            .frame(maxWidth: 230, alignment: .leading)
            if let scene = store.currentSceneID {
                SceneStyleLink(session: session, project: project, scene: scene, style: plan.stylePreset)
            }
        }
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Shot").font(.callout.weight(.semibold))
                Spacer()
                ltxWritePromptButton
                if !store.isReadOnly, plan.writtenShot != nil, let draft = shot.prompt, !draft.text.isEmpty {
                    Button("Use Blockout draft") { cancelLTXPromptWrite(); plan.writtenShot = nil }
                        .buttonStyle(.link).font(.caption)
                }
            }
            ltxWriteProgressRow
            ShotWritingEditor(
                title: "Shot",
                text: Binding(
                    get: { plan.shotText(for: shot) },
                    set: { cancelLTXPromptWrite(); plan.writtenShot = $0 }
                ),
                readOnly: store.isReadOnly, names: bound.map(\.name), triggers: triggers + importedTriggers,
                rewriter: shotTextRewriter
            )
            .field(height: 174)
            if plan.writtenShot == nil, let draft = shot.prompt, let scene = store.currentScene,
               draft.sceneRevision < scene.revision {
                Text("The scene has changed since Blockout wrote this. Check that it still fits, or write it again.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
        let audioLayout = session.advancedUser
            ? AnyLayout(HStackLayout(alignment: .top, spacing: 12))
            : AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
        audioLayout {
            writingField("Soundscape", input: "soundscape", help: ShotStepHelp.audio)
            writingField("Music", input: "music")
        }
        if session.advancedUser {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 3) {
                        Text("References").font(.callout.weight(.semibold))
                        ShotInfo(ShotStepHelp.references)
                    }
                    .frame(height: 22)
                    editor("References", input: "reference_sections")
                }
                VStack(alignment: .leading, spacing: 5) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 4) { nagSwitch; nagStrength }
                            .fixedSize(horizontal: true, vertical: false)
                        VStack(alignment: .leading, spacing: 4) { nagSwitch; nagStrength }
                    }
                    .frame(minHeight: 22)
                    editor("Negative Guidance", input: "negative")
                        .disabled(!plan.branches.contains(.nag))
                }
                .containerRelativeFrame(.horizontal) { width, _ in width * 0.53 }
            }
            .disabled(shot.model == .ltx25)
        }
    }

    private var styleTitle: String {
        if let preset = plan.stylePreset { return preset.rawValue }
        let saved = plan.controls[ShotPlan.style.fieldID]?.stringValue ?? ""
        return saved.isEmpty ? "Choose style" : saved
    }

    private func writingField(_ title: String, input: String, help: String? = nil) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 3) {
                Text(title).font(.callout.weight(.semibold))
                if let help { ShotInfo(help) }
            }
            editor(title, input: input)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func editor(_ title: String, input: String) -> some View {
        let address = H3CockpitFieldAddress(node: "35", input: input)
        let text = Binding(get: {
            ShotAdvancedControls.graph?.value(at: address, overrides: plan.overrides)?.stringValue ?? ""
        }, set: { plan.controls[address.fieldID] = .string($0) })
        return ShotWritingEditor(title: title, text: text, readOnly: store.isReadOnly)
            .field(height: session.advancedUser ? 88 : 58)
    }

    @ViewBuilder private var generation: some View {
        let frame = ShotFrame(shot: shot, plan: plan)
        aspectPicker(frame)
        if session.advancedUser,
           let field = ShotPlan.catalog?.fields.first(where: { $0.address == ShotPlan.megapixels }),
           let minimum = field.minimum, let maximum = field.maximum, let step = field.step {
            numberField("Megapixels", unit: "MP", value: Binding(get: { frame.megapixels }, set: { value in
                guard value != frame.megapixels, (minimum ... maximum).contains(value) else { return }
                changeFrame(nil, value)
            }), range: minimum ... maximum, step: step, precision: .fractionLength(2 ... 5))
        }
        VStack(alignment: .leading, spacing: 5) {
            Text("Resolution").font(.callout.weight(.semibold))
            switch Result(catching: frame.resolution) {
            case let .success(canvas): Text("\(String(canvas.width)) × \(String(canvas.height)) px")
            case let .failure(error): Text(error.localizedDescription)
            }
        }
        numberField("Duration", unit: "seconds", value: Binding(get: { plan.duration(for: shot) }, set: { seconds in
            guard seconds.isFinite, seconds > 0, seconds <= shot.model.maximumShotSeconds else { return }
            do {
                var updated = plan
                updated.requestedSeconds = seconds
                try store.together(named: "Change duration", shot: shot.id, repeats: true) {
                    let frames = ShotPlan.frameCount(seconds: seconds, model: shot.model)
                    try store.perform(.setFrameCount(shot.id, frames))
                    try savePlan(updated)
                }
            } catch { session.show(error) }
        }), range: 1 ... shot.model.maximumShotSeconds, step: 1, precision: .fractionLength(0 ... 3))
        Divider()
    }

    @ViewBuilder private var speed: some View {
        let address = H3CockpitFieldAddress(node: "49", input: "preset")
        if let graph = ShotAdvancedControls.graph,
           let field = ShotPlan.catalog?.fields.first(where: { $0.address == address }) {
            let current = plan.value(for: field, graph: graph)?.stringValue ?? ""
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 3) {
                    Text("Speed").font(.callout.weight(.semibold))
                    ShotInfo(ShotStepHelp.speed)
                    if session.advancedUser, current == "Custom" || !ShotAdvancedControls.fields(
                        in: .speedModifiers,
                        plan: plan,
                        graph: graph
                    ).isEmpty {
                        Spacer(minLength: 4)
                        ShotSpeedSettings(plan: $plan, custom: current == "Custom", readOnly: store.isReadOnly)
                    }
                }
                let options = (field.options ?? []).filter { session.advancedUser || $0 != "Custom" }
                dropdown(
                    "Speed",
                    current: current == "Custom" && !session.advancedUser ? "Saved speed" : current,
                    options: options
                ) { plan.controls[address.fieldID] = .string($0) }
            }
        }
    }

    private func dropdown(
        _ title: String,
        current: String,
        options: [String],
        select: @escaping (String) -> Void
    ) -> some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button { select(option) } label: {
                    if option == current { Label(option, systemImage: "checkmark") } else { Text(option) }
                }
            }
        } label: {
            HStack {
                Text(current).lineLimit(1)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down").imageScale(.small)
            }
            .padding(.horizontal, 9)
            .frame(height: 27)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 6))
            .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(.separator) }
        }
        .menuStyle(.button).buttonStyle(.plain).menuIndicator(.hidden)
        .disabled(store.isReadOnly)
        .accessibilityLabel(title)
        .accessibilityValue(current)
    }
}

private extension ShotSetupStep {
    func aspectPicker(_ frame: ShotFrame) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Aspect Ratio").font(.callout.weight(.semibold))
                if !ShotAspect.choices.contains(where: { $0 == frame.aspect }) {
                    Text(frame.title).foregroundStyle(.secondary)
                }
            }
            HStack(spacing: 1) {
                ForEach(ShotAspect.choices, id: \.self) { aspect in
                    let selected = frame.aspect == aspect
                    Button {
                        changeFrame(aspect, nil)
                    } label: {
                        VStack(spacing: 4) {
                            RoundedRectangle(cornerRadius: 2)
                                .strokeBorder(lineWidth: 1.2)
                                .frame(width: min(22, 15 * aspect.ratio), height: min(15, 22 / aspect.ratio))
                                .frame(height: 16)
                            Text(aspect.rawValue).font(.caption)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 4)
                        .background {
                            if selected {
                                RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .controlBackgroundColor))
                                    .shadow(color: .black.opacity(0.16), radius: 1, y: 1)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(aspect.rawValue)
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(3)
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 7))
        }
    }

    func numberField(
        _ title: String, unit: String, value: Binding<Double>, range: ClosedRange<Double>,
        step: Double, precision: FloatingPointFormatStyle<Double>.Configuration.Precision
    ) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(title).font(.callout.weight(.semibold))
            HStack(spacing: 4) {
                TextField(title, value: value, format: .number.precision(precision))
                    .textFieldStyle(.plain)
                    .fixedSize()
                Text(unit).foregroundStyle(.secondary).lineLimit(1).fixedSize()
                Spacer(minLength: 2)
                Stepper(title, value: value, in: range, step: step)
                    .labelsHidden()
            }
            .padding(.horizontal, 7).padding(.vertical, 3)
            .background(Color(nsColor: .textBackgroundColor), in: RoundedRectangle(cornerRadius: 5))
            .overlay { RoundedRectangle(cornerRadius: 5).strokeBorder(.separator) }
        }
    }

    var productionPicker: some View {
        Picker("New shots", selection: Binding(
            get: { project.defaultRenderModel },
            set: { model in
                do {
                    try session.production?.saveDefaultRenderModel(model)
                    for open in session.sceneStores.values {
                        open.defaultRenderModel = model
                    }
                } catch { session.show(error) }
            }
        )) {
            ForEach(ShotRenderModel.allCases, id: \.self) { Text($0.title).tag($0) }
        }
        .disabled(store.isReadOnly)
        .help("The production default applies to new shots. Existing shots keep their model.")
    }

    var shotPicker: some View {
        Picker("Render model", selection: Binding(get: { shot.model }, set: { model in
            do {
                try store.perform(.setRenderModel(shot.id, model))
                cancelLTXPromptWrite()
            } catch { session.show(error) }
        })) {
            ForEach(ShotRenderModel.allCases, id: \.self) { Text($0.title).tag($0) }
        }
    }
}

extension ShotSetupStep {
    @ViewBuilder private var ltxWritePromptButton: some View {
        if !store.isReadOnly, shot.model == .ltx25 {
            Button(plan.hasShotText(for: shot) ? "Write LTX prompt again" : "Write LTX prompt") {
                writeLTXPrompt()
            }
            .buttonStyle(.link).font(.caption)
            .disabled(ltxPromptTask != nil)
            .help(
                "Write a native LTX-2.5 prompt from the current scene facts with your shot prompt model."
            )
        }
    }

    @ViewBuilder private var ltxWriteProgressRow: some View {
        if ltxPromptTask != nil {
            HStack(spacing: 8) {
                ProgressView("Writing prompt…").controlSize(.small)
                Button("Cancel") { cancelLTXPromptWrite() }
                    .buttonStyle(.link).font(.caption)
                    .accessibilityLabel("Cancel writing the LTX prompt")
            }
        }
    }

    private func cancelLTXPromptWrite() {
        ltxPromptRequestID = nil
        ltxPromptTask?.cancel()
        ltxPromptTask = nil
    }

    private func writeLTXPrompt() {
        guard ltxPromptTask == nil, shot.model == .ltx25 else { return }
        let requestID = UUID()
        let targetShotID = shot.id
        let capturedWrittenShot = plan.writtenShot
        let adapterTriggers = project.adapterTriggers(for: plan, library: session.adapterLibrary)
        let currentPlan = plan
        ltxPromptRequestID = requestID
        shotTextRewriter.focus()
        ltxPromptTask = Task { @MainActor in
            defer {
                if ltxPromptRequestID == requestID {
                    ltxPromptRequestID = nil
                    ltxPromptTask = nil
                }
            }
            var draft = currentPlan
            let written = await Self.writeLTXPrompt(
                project: project,
                scene: scene,
                shot: shot,
                plan: &draft,
                catalog: store.catalog,
                session: session,
                adapterTriggers: adapterTriggers,
                currentShotID: { ltxPromptRequestID == requestID ? store.currentShot?.id : nil },
                currentWrittenShot: { plan.writtenShot }
            )
            guard written, ltxPromptRequestID == requestID,
                  store.currentShot?.id == targetShotID,
                  plan.writtenShot == capturedWrittenShot else { return }
            applyWritten(draft.writtenShot, over: capturedWrittenShot)
            AccessibilityNotification.Announcement("LTX-2.5 prompt written.").post()
        }
    }

    /// Cmd+Z in the shot text takes the written prompt back, and a shot that followed Blockout follows it again.
    private func applyWritten(_ written: String?, over earlier: String?) {
        let replaced = written.map { text in
            shotTextRewriter.replace(
                with: text, undo: { plan.writtenShot = earlier }, redo: { plan.writtenShot = text }
            )
        }
        if replaced != true { plan.writtenShot = written }
    }

    @MainActor
    @discardableResult
    static func writeLTXPrompt(
        project: ProductionProject,
        scene: PrevisScene,
        shot: Shot,
        plan: inout ShotPlan,
        catalog: ContentCatalog,
        session: StudioSession,
        adapterTriggers: [UUID: [String]] = [:],
        transport: any HTTPStreamingTransport = URLSessionTransport(),
        waitForDeadline: @escaping @Sendable (ContinuousClock.Instant) async throws -> Void = { deadline in
            try await Task.sleep(until: deadline, clock: .continuous)
        },
        currentShotID: (@MainActor () -> ShotID?)? = nil,
        currentWrittenShot: (@MainActor () -> String?)? = nil,
        persist: ((ShotPlan) throws -> Void)? = nil
    ) async -> Bool {
        guard shot.model == .ltx25 else { return false }
        let prior = plan.writtenShot
        do {
            let facts = try project.ltxPromptFacts(
                scene: scene, shot: shot, plan: plan, catalog: catalog, adapterTriggers: adapterTriggers
            )
            let prompt = try await ShotPromptWriter.writeLTX(
                facts,
                using: { try await session.promptEndpoint(for: .writeShotPrompt, transport: transport) },
                waitForDeadline: waitForDeadline
            )
            try Task.checkCancellation()
            if let currentShotID, currentShotID() != shot.id { return false }
            if let currentWrittenShot, currentWrittenShot() != prior { return false }
            var updated = plan
            updated.writtenShot = prompt.text
            try persist?(updated)
            plan = updated
            return true
        } catch is CancellationError {
            plan.writtenShot = prior
            return false
        } catch {
            plan.writtenShot = prior
            if Task.isCancelled { return false }
            if let currentShotID, currentShotID() != shot.id { return false }
            if let currentWrittenShot, currentWrittenShot() != prior { return false }
            session.errorMessage = StudioSession.describePromptError(error)
            return false
        }
    }
}
