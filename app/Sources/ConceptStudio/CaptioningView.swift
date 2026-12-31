import ConceptCore
import SwiftUI

private struct ProviderModelRefreshIdentity: Equatable {
    let cacheKey: ProviderModelCacheKey
    let usesChatGPT: Bool
}

struct CaptioningView: View {
    @Bindable var session: StudioSession
    @State private var overwrite = false
    @State private var refreshingModels = false
    @State private var catalogRequestGeneration = 0
    @State private var modelCatalogStatus: String?
    @State private var testingConnection = false
    @State private var connectionTestStatus: String?
    @State private var bundledSkills: [BundledSkill]?

    var captionFormatSelection: Binding<String> {
        Binding(
            get: { session.project?.job.profile ?? ModelTable.shared.defaultRow.captions.imageProfile },
            set: { profile in
                guard !session.demoMode else { return }
                session.project?.job.profile = profile
                session.saveProject()
            }
        )
    }

    private var captionAccount: Binding<ModelAccount> {
        Binding(get: { session.captionerAccount }, set: { session.chooseCaptionAccount($0) })
    }

    private var criticAccount: Binding<ModelAccount> {
        Binding(get: { session.reviewerAccount }, set: { session.chooseCriticAccount($0) })
    }

    private var criticModel: Binding<String> {
        Binding(get: { session.criticModel }, set: { session.chooseCriticModel($0) })
    }

    var body: some View {
        HStack(alignment: .top, spacing: 20) {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) { results }.padding(.trailing, 4)
            }
            // The prints give way first, so a narrow window never cuts off the settings beside them.
            .frame(minWidth: 0, maxWidth: .infinity)
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    StudioSection(
                        title: "How captions are written",
                        subtitle: "Choose a model and the format your training model needs."
                    ) {
                        Form {
                            Picker("Captioning account", selection: captionAccount) {
                                ForEach(ProviderChoices.accounts, id: \.self) {
                                    Text(ProviderChoices.title($0)).tag($0)
                                }
                            }.disabled(session.busy)
                            if session.captionerAccount == .chatgpt, !session.demoMode {
                                ChatGPTModelPicker(
                                    title: "Model", model: $session.modelName, models: session.chatGPT.availableModels
                                ).disabled(session.busy)
                            } else {
                                ProviderModelPicker(
                                    title: "Model",
                                    providerKind: session.endpointKind,
                                    model: $session.modelName,
                                    choices: availableModels,
                                    isRefreshing: refreshingModels,
                                    refresh: { Task { await refreshModels(force: true) } }
                                ).disabled(session.busy)
                            }
                            if !session.demoMode { AdapterUsePicker(session: session, title: "Adapter is for") }
                            Picker("Caption format", selection: captionFormatSelection) {
                                ForEach(profiles, id: \.self) { Text(Self.profileTitle($0)).tag($0) }
                            }.disabled(session.demoMode)
                        }.formStyle(.columns).disabled(session.busy)
                        if session.projectUsesAnotherSelfHostedModel { currentDefaultModelNotice }
                        if session.hasH3Clips {
                            H3AudioControls(workspace: session.gpu).disabled(session.busy)
                            StudioTermsHelp(terms: [.trainAudio, .captionFormat])
                        }
                        SettingsLink { Text("Choose models for every job…") }
                            .help("Opens Settings, where Models lists what each job uses.")
                        if !session.demoMode, session.captionerAccount != .chatgpt {
                            if let modelCatalogStatus {
                                Text(modelCatalogStatus)
                                    .font(.callout)
                                    .foregroundStyle(StudioStyle.supportingText)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        HStack(spacing: 12) {
                            Button(testingConnection ? "Testing connection…" : "Test captioning connection") {
                                testConnection()
                            }
                            .disabled(session.busy || session.editing || refreshingModels)
                            .help(
                                "Sends a small request with the selected account and model. "
                                    + "It uses that account’s credits or ChatGPT allowance, "
                                    + "but saves no project captions."
                            )
                            if testingConnection {
                                ProgressView().controlSize(.small)
                                Button("Cancel test") { session.cancel() }
                                    .help("Cancels the request. The test never writes project captions.")
                            } else if let connectionTestStatus {
                                Label(
                                    connectionTestStatus,
                                    systemImage: connectionTestStatus == "Connection succeeded."
                                        ? "checkmark.circle"
                                        : "exclamationmark.triangle"
                                )
                                .font(.callout)
                                .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        if session.demoMode {
                            Text("The demo uses prepared FLUX captions, so its format stays fixed. "
                                + "In a real project, choose the format your training model expects.")
                                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        if session.captionerAccount == .chatgpt
                            || (session.useCritic && session.reviewerAccount == .chatgpt) {
                            ChatGPTCaptioningControls(session: session)
                        }
                        Text(
                            "The captioning model describes each selected image or clip according to your concept. "
                                + "The caption format is the text structure expected by the diffusion model "
                                + "you will train."
                        )
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        if session.project?.job.adultContent == true {
                            StudioNotice(
                                "For adult content, use a self-hosted caption model that supports explicit images. "
                                    +
                                    "Hosted models can refuse these images. "
                                    + "Review your caption model’s licence and content policy.",
                                symbol: "server.rack"
                            )
                        }
                        Toggle("Have a second model check the caption", isOn: $session.useCritic)
                            .disabled(session.busy)
                        if session.useCritic {
                            Form {
                                Picker("Reviewer account", selection: criticAccount) {
                                    ForEach(ProviderChoices.accounts, id: \.self) {
                                        Text(ProviderChoices.title($0)).tag($0)
                                    }
                                }.disabled(session.busy)
                                if session.reviewerAccount == .chatgpt, !session.demoMode {
                                    ChatGPTModelPicker(
                                        title: "Reviewer model", model: criticModel,
                                        models: session.chatGPT.availableModels
                                    ).disabled(session.busy)
                                } else {
                                    TextField("Reviewer model", text: criticModel)
                                }
                                if session.criticKind == "vllm" {
                                    TextField(
                                        "Reviewer server URL (blank uses Settings)",
                                        text: $session.criticRequestBaseURL
                                    )
                                }
                            }.formStyle(.columns).disabled(session.busy)
                            Text(
                                "The reviewer can reject a caption with notes. "
                                    + "It reads the same target, can request a revision and check it again, "
                                    + "and uses additional account credits."
                            )
                            .font(.callout).foregroundStyle(StudioStyle.supportingText)
                        }
                        DisclosureGroup("Caption instructions and custom skills") {
                            VStack(alignment: .leading, spacing: 12) {
                                Text(session.project?.job.skill == nil
                                    ? "Using the bundled concept-boundary instructions."
                                    : "Using your selected instruction folder:")
                                if let path = session.project?.job.skill {
                                    Text(path).font(.callout).textSelection(.enabled)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                                HStack {
                                    Button("Choose skill folder…") {
                                        if let url = ProjectAccess.chooseFolder(prompt: "Choose skill") {
                                            session.chooseSkill(url)
                                        }
                                    }
                                    if session.project?.job.skill != nil {
                                        Button("Use bundled") { session.useBundledSkill() }
                                    }
                                }
                                Button("Read the built-in skills…") { bundledSkills = BundledSkill.all() }
                                    .help("Shows the caption-writing instructions that ship with the app.")
                                Text(
                                    "A skill folder supplies the caption-writing instructions "
                                        + "and its available formats."
                                )
                                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                                StudioTermsHelp(terms: [.captionSkill, .captionFormat, .conceptBoundary])
                            }.padding(.top, 12)
                        }.disabled(session.busy)
                        if !session.advancedUser {
                            let overrides = session.advancedCaptionOverrides
                                + (overwrite ? ["Re-caption existing model captions"] : [])
                            if !overrides.isEmpty {
                                StudioNotice("Advanced settings still in force: " + overrides.joined(separator: "; ")
                                    + ". Turn on Advanced user to edit them.")
                            }
                        }
                        if session.advancedUser {
                            DisclosureGroup("Advanced model and batch controls") {
                                Form {
                                    Picker("Thinking effort", selection: $session.modelThinking) {
                                        ForEach(ThinkingLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                    }
                                    if session.useCritic {
                                        Picker("Reviewer thinking effort", selection: $session.criticThinking) {
                                            ForEach(ThinkingLevel.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                        }
                                    }
                                    Picker("Structured response mode", selection: $session.outputMode) {
                                        ForEach(OutputMode.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                                    }
                                    Stepper(
                                        "\(session.concurrency) samples at once",
                                        value: $session.concurrency,
                                        in: 1 ... 16
                                    )
                                    if session.endpointKind == "vllm" {
                                        TextField(
                                            "Server URL for this project (blank uses Settings)",
                                            text: $session.requestBaseURL
                                        )
                                    }
                                    Toggle("Re-caption existing model captions", isOn: $overwrite)
                                    Text(
                                        "Final captions are always protected. "
                                            + "Turn this on to replace earlier model captions."
                                    )
                                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                                    StudioTermsHelp(terms: [.thinking, .structuredOutput, .vllm])
                                }.formStyle(.columns).padding(.top, 12)
                            }.disabled(session.busy)
                        }
                    }
                    if session.showsCaptioningPod {
                        Divider()
                        VStack { podCaptioning }
                    }
                }.padding(.bottom, 4)
            }
            .frame(width: 370)
            .padding(.leading, 20)
            .overlay(alignment: .leading) { Rectangle().fill(.separator).frame(width: 1) }
        }
        .safeAreaInset(edge: .bottom, spacing: 0) { captionAction }
        .sheet(isPresented: Binding(get: { bundledSkills != nil }, set: { if !$0 { bundledSkills = nil } })) {
            BundledSkillsView(skills: bundledSkills ?? [])
        }
        .task(id: session.usesChatGPTForThisRun) { await session.prepareChatGPTModels() }
        .onChange(of: session.chatGPT.selectedAccountID) { _, _ in
            Task { await session.prepareChatGPTModels() }
        }
        .onChange(of: session.openAIUsesChatGPT) { _, _ in session.rememberChoices() }
        .onChange(of: session
            .providerModelChoices[session.providerModelCacheKey(for: session.endpointKind)]) { _, models in
                modelCatalogStatus = models.map { "\($0.count) models listed." }
        }
        .onChange(of: modelCatalogTaskID) { _, _ in
            catalogRequestGeneration &+= 1
            refreshingModels = false
            modelCatalogStatus = nil
        }
        .task(id: modelCatalogTaskID) { await refreshModels() }
    }

    @ViewBuilder private var results: some View {
        if session.demoMode {
            Picker("Simulated outcome", selection: $session.scenario) {
                ForEach(DemoScenario.allCases) { Text($0.rawValue.capitalized).tag($0) }
            }
            Text(
                "These are prepared FLUX captions for the 24 synthetic demo photos. "
                    + "No captioning model is called. Enable the reviewer to simulate rejection, "
                    + "or choose Failed or Unusable to inspect those outcomes."
            )
            .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
        if session.unmappedCount > 0 {
            StudioNotice(
                "\(session.unmappedCount) samples still need concept assignments. "
                    + "They will be skipped until you confirm them.",
                symbol: "person.crop.rectangle"
            )
        }
        if session.unprotectedImportedCount > 0 {
            HStack(alignment: .firstTextBaseline, spacing: 12) {
                Text(
                    "\(session.unprotectedImportedCount) imported captions can be replaced "
                        + "when overwrite is on."
                )
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
                Button("Protect imported captions", systemImage: "lock") {
                    session.protectImportedCaptions()
                }
                .disabled(session.busy || session.editing || session.demoMode)
                .help("Mark all imported captions as final so captioning runs skip them.")
            }
        }
        if session.project?.images.isEmpty == true {
            ContentUnavailableView(
                "Import images or clips first",
                systemImage: "photo.on.rectangle",
                description: Text("Use Images to add the training data for your concept.")
            )
        }
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 165), spacing: 15, alignment: .top)],
            alignment: .leading, spacing: 16
        ) {
            ForEach(session.project?.images ?? []) { image in developingPrint(image) }
        }
    }

    private func developingPrint(_ image: ProjectImage) -> some View {
        let partial = session.partialCaptions[image.id] ?? ""
        let state = image.captionState
        return VStack(alignment: .leading, spacing: 0) {
            TrainingTargetPreview(url: image.url, fill: true)
                .frame(maxWidth: .infinity).frame(height: 160).clipped()
                .mediaViewerPreview(.project(image.id), among: MediaViewerItem.projects(session.project?.images ?? []))
            VStack(alignment: .leading, spacing: 6) {
                Group {
                    if !partial.isEmpty {
                        Text(partial).font(.system(size: 12.5)).foregroundStyle(InstantPrint.inkSecondary)
                            .lineLimit(2).accessibilityLabel("Caption in progress. Not saved yet. \(partial)")
                    } else if image.caption.isEmpty {
                        Color.clear
                    } else {
                        TriggerCaption(text: image.caption, triggers: triggers)
                    }
                }
                .frame(height: 32, alignment: .topLeading)
                if !partial.isEmpty {
                    PrintStateChip(state: .other("Writing…"))
                } else if state.needsAttention {
                    PrintStateChip(state: .attention(nil))
                } else if state == .ready {
                    PrintStateChip(state: .other(session.runPendingIDs
                            .contains(image.id) ? "Waiting" : "Not captioned yet"))
                } else {
                    PrintStateChip(state: .other(state.label))
                }
                if state.needsAttention || !image.notes.isEmpty {
                    Text(([state.label] + image.notes).joined(separator: ". "))
                        .font(.system(size: 11.5)).foregroundStyle(InstantPrint.ink)
                        .lineLimit(4).fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 7).padding(.vertical, 5)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            state.needsAttention ? InstantPrint.attention : InstantPrint.filterTrack,
                            in: RoundedRectangle(cornerRadius: 5)
                        )
                }
            }
            .padding(.horizontal, 6).padding(.top, 6).padding(.bottom, 8)
        }
        .padding([.horizontal, .top], 6)
        .background(state.needsAttention ? InstantPrint.attentionWash : InstantPrint.paper)
        .clipShape(RoundedRectangle(cornerRadius: 4))
        .shadow(color: .black.opacity(0.10), radius: 3, x: 0, y: 1.5)
        .environment(\.colorScheme, .light)
        .help(image.id)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(image.id), \(state.label)")
    }

    private var captionAction: some View {
        VStack(spacing: 12) {
            Divider()
            HStack(spacing: 16) {
                Button("Start captioning", systemImage: "play.fill") { session.caption(overwrite: overwrite) }
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint).fixedSize()
                    .keyboardShortcut(.return, modifiers: .command)
                    .help("Start captioning (⌘↩)")
                    .disabled(session.busy || session.project?.images.isEmpty != false
                        || (!session.demoMode && session.usesChatGPTForThisRun && !session.chatGPTReady))
                    .disabled(session.chatGPTConfigurationIssue != nil)
                Text(captionCost)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }.padding(.vertical, 10)
            if let clipCaptioningNote {
                Text(clipCaptioningNote)
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }.instantPrintGround()
    }

    static func profileTitle(_ profile: String) -> String {
        if profile == "plain" { return "Plain prose" }
        return ModelTable.shared.captionTitles[profile] ?? profile
    }
}

private extension CaptioningView {
    var captionCost: String {
        if session.project?.images.isEmpty != false {
            return "No images or clips are included. Include at least one on Images before captioning."
        }
        if session.demoMode { return "Shows prepared captions. No model request or charge." }
        if session.usesChatGPTForThisRun {
            return "Requests to ChatGPT use your plan. Any other account uses its own credits."
        }
        return "Uses your provider account credits. Hosted captioning needs no rented GPU."
    }

    var availableModels: [ProviderModelChoice] {
        ProviderModelCatalog.forCaptioning(
            session.providerModelChoices[session.providerModelCacheKey(for: session.endpointKind)] ?? [],
            includesVideo: projectHasClips,
            on: session.captionerAccount
        )
    }

    var projectHasClips: Bool {
        session.project?.images.contains { Sources.isVideo(Sources.suffix(of: $0.id)) } == true
    }

    var profiles: [String] {
        (try? session.selectedSkill().profiles())
            ?? [session.project?.job.profile ?? ModelTable.shared.defaultRow.captions.imageProfile]
    }

    var triggers: [String] {
        session.project?.job.concepts.map(\.trigger) ?? []
    }

    var clipCaptioningNote: String? {
        let account = session.captionerAccount, model = session.modelName
        guard !session.demoMode, projectHasClips, session.models.seesFrames(model, on: account) else { return nil }
        var note = "\(session.models.name(of: model, on: account)) follows the clip through numbered frames in "
            + "time order. It does not hear it."
        if session.hasH3Clips {
            note += session.gpu.trainAudio
                ? " For H3 clips with sound, turn off Train audio to caption their picture and motion, "
                + "or choose a captioner that can hear the clip."
                : " Train audio is off, so both H3 audio fields use N/A."
        }
        return note
    }

    var modelCatalogTaskID: ProviderModelRefreshIdentity {
        ProviderModelRefreshIdentity(
            cacheKey: session.providerModelCacheKey(for: session.endpointKind),
            usesChatGPT: session.openAIUsesChatGPT
        )
    }

    @MainActor
    func refreshModels(force: Bool = false) async {
        guard !session.demoMode, session.captionerAccount != .chatgpt else { return }
        let kind = session.endpointKind
        let cacheKey = session.providerModelCacheKey(for: kind)
        let requestID = modelCatalogTaskID
        if !force, let models = session.providerModelChoices[cacheKey] {
            modelCatalogStatus = "\(models.count) models listed."
            return
        }
        modelCatalogStatus = nil
        catalogRequestGeneration &+= 1
        let generation = catalogRequestGeneration
        refreshingModels = true
        defer {
            if generation == catalogRequestGeneration { refreshingModels = false }
        }
        do {
            let models = try await session.refreshProviderModels(for: kind)
            try Task.checkCancellation()
            guard requestID == modelCatalogTaskID else { return }
            modelCatalogStatus = "\(models.count) models listed."
        } catch is CancellationError {
            // A provider switch cancels the previous catalog request.
        } catch {
            if requestID == modelCatalogTaskID { modelCatalogStatus = error.localizedDescription }
        }
    }

    @MainActor
    func testConnection() {
        connectionTestStatus = nil
        testingConnection = true
        let generation = session.chatGPTWorkGeneration
        let started = session.perform("Testing captioning connection…") {
            defer { testingConnection = false }
            do {
                if session.demoMode {
                    connectionTestStatus = "Demo connection works locally; no key or network used."
                    return
                }
                if session.captionerAccount == .chatgpt {
                    await session.prepareChatGPTModels(duringConnectionTest: true)
                    try Task.checkCancellation()
                    guard generation == session.chatGPTWorkGeneration, !session.demoMode else {
                        throw CancellationError()
                    }
                    if session.chatGPT.availableModels.isEmpty, let issue = session.chatGPT.errorMessage {
                        throw StudioError.message(issue)
                    }
                }
                let endpoint = try session.endpoint()
                _ = try await endpoint.client.request(
                    instructions: "Return a Caption object with caption set to connected.",
                    messages: [.user("Test connection")],
                    output: OutputRequest(
                        name: Caption.schemaName,
                        schema: Caption.jsonSchema,
                        mode: endpoint.outputMode
                    ),
                    settings: endpoint.settings
                )
                connectionTestStatus = "Connection succeeded."
                session.message = "Captioning connection succeeded."
            } catch is CancellationError {
                connectionTestStatus = "Test cancelled. No project captions were written."
            } catch {
                connectionTestStatus = StudioSession.describe(error)
                session.message = "Captioning connection test failed."
            }
        }
        if !started { testingConnection = false }
    }
}

extension CaptioningView {
    var podCaptioning: some View {
        DisclosureGroup("Optional: caption on a cloud GPU") {
            VStack(alignment: .leading, spacing: 14) {
                Text("Hosted captioning needs no cloud GPU. To caption with your own model instead, rent a cloud GPU "
                    + "for captioning and start its caption server, then review and publish before training.")
                    .foregroundStyle(StudioStyle.supportingText)
                Button("Rent or choose a cloud GPU for captioning") {
                    session.gpu.rentsCaptionServer = true
                    session.step = .pods
                }
                Text("The caption server starts \(session.gpu.captionModel). "
                    + "Choose this model above, with the account My cloud GPU / custom server.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
                    .fixedSize(horizontal: false, vertical: true)
                Button("Start caption server and use this cloud GPU") { session.usePodCaptionServer() }
                    .disabled(session.busy || !session.gpu.hasRunningPod
                        || session.gpu.podImageRefused || !session.gpu.captionServerInstalled)
                if session.gpu.hasRunningPod, session.gpu.podImageRefused {
                    Text(GPUWorkspace.refusedPodImageMessage)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                } else if session.gpu.hasRunningPod, !session.gpu.captionServerInstalled {
                    Text(GPUWorkspace.noCaptionServer)
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                if let progress = session.gpu.captionStartupProgress {
                    ProgressView(progress)
                        .font(.callout)
                }
                if session.usingPodCaptioner {
                    if !session.gpu.podImageRefused {
                        StudioNotice(
                            "Using your authenticated cloud GPU’s caption server.",
                            symbol: "server.rack"
                        )
                    }
                    Button("Use my Settings server instead") {
                        session.usingPodCaptioner = false
                        session.requestBaseURL = ""
                    }
                }
                StudioTermsHelp(terms: [.vllm, .capQwen, .cloudGPU])
            }.padding(.top, 12)
        }.disabled(session.busy)
    }
}

private extension CaptioningView {
    var currentDefaultModelNotice: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("This project uses a different caption model.")
            Text("Current default: \(ProviderChoices.defaultSelfHostedModel)")
                .foregroundStyle(StudioStyle.supportingText)
                .fixedSize(horizontal: false, vertical: true)
            Button("Use current default") { session.useDefaultSelfHostedCaptionModel() }
                .disabled(session.busy || session.editing)
        }.font(.callout)
    }
}
