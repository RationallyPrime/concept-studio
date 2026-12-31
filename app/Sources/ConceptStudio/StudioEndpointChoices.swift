import ConceptCore
import Foundation

/// The captioning providers the app offers, in menu order, with their display names. Views list providers from
/// here; nothing else hard-codes provider vocabulary. Their models come from `ModelList`.
enum ProviderChoices {
    static let defaultSelfHostedModel = "RationallyPrime/CapQwen3.6-27B-BLIP3o-Long-Caption-Distilled-FP8-NVFP4"

    struct Provider: Equatable, Identifiable {
        let kind: String
        let title: String
        var id: String {
            kind
        }
    }

    static let all: [Provider] = [
        Provider(kind: "openrouter", title: "OpenRouter gateway"),
        Provider(kind: "vercel", title: "Vercel AI Gateway"),
        Provider(kind: "gateway/anthropic", title: "Pydantic AI Gateway"),
        Provider(kind: "google", title: "Google Gemini"),
        Provider(kind: "anthropic", title: "Anthropic Claude"),
        Provider(kind: "openai", title: "OpenAI"),
        Provider(kind: "vllm", title: "My cloud GPU / custom server"),
    ]

    /// The provider a fresh install starts with.
    static let defaultKind = "openrouter"

    static var kinds: [String] {
        all.map(\.kind)
    }

    static func keyURL(for account: String) -> URL? {
        switch account {
        case "openrouter": URL(string: "https://openrouter.ai/settings/keys")
        case "vercel": URL(string: "https://vercel.com/ai-gateway")
        case "gateway": URL(string: "https://logfire.pydantic.dev")
        case "google": URL(string: "https://aistudio.google.com/apikey")
        case "anthropic": URL(string: "https://console.anthropic.com/settings/keys")
        case "openai": URL(string: "https://platform.openai.com/api-keys")
        default: nil
        }
    }

    static func title(_ kind: String) -> String {
        all.first { $0.kind == kind }?.title ?? kind
    }

    /// CapQwen's measured caption path disables reasoning. An explicit request setting always wins.
    static func captionSettings(kind: String, model: String, settings: JSONObject) -> JSONObject {
        guard kind == "vllm", model == defaultSelfHostedModel else { return settings }
        if let extra = settings["extra_body"], extra.objectValue == nil { return settings }
        var result = settings
        var extra = settings["extra_body"]?.objectValue ?? [:]
        if let template = extra["chat_template_kwargs"], template.objectValue == nil { return settings }
        var template = extra["chat_template_kwargs"]?.objectValue ?? [:]
        if template["enable_thinking"] == nil { template["enable_thinking"] = .bool(false) }
        extra["chat_template_kwargs"] = .object(template)
        result["extra_body"] = .object(extra)
        return result
    }
}

@MainActor
extension StudioSession {
    var assistantProviderNotice: String {
        if endpointKind == "openai", openAIUsesChatGPT { return "Uses your ChatGPT plan." }
        if endpointKind == "vllm" {
            return usingPodCaptioner ? "Uses the captioning server on your rented cloud GPU."
                : "Uses your configured captioning server."
        }
        return "Uses \(ProviderChoices.title(endpointKind)) and may spend account credits."
    }

    private nonisolated static let vettedPodImagePattern: String? = {
        guard let url = Bundle.module.url(
                  forResource: "vetted-pod-image",
                  withExtension: "pattern",
                  subdirectory: "Training"
              ),
              let source = try? String(contentsOf: url, encoding: .utf8) else { return nil }
        let pattern = source.trimmingCharacters(in: .whitespacesAndNewlines)
        return pattern.isEmpty ? nil : "\\A(?:\(pattern))\\z"
    }()

    nonisolated static func isVettedPodImage(_ image: String?) -> Bool {
        guard let image, let pattern = vettedPodImagePattern else { return false }
        let trimmed = image.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.range(of: pattern, options: .regularExpression) != nil
    }

    var vllmTargetURL: String {
        requestBaseURL.isEmpty ? customBaseURL : requestBaseURL
    }

    var criticTargetURL: String {
        criticRequestBaseURL.isEmpty ? customBaseURL : criticRequestBaseURL
    }

    func loadSavedChoices() {
        endpointKind = preferences.string(forKey: "endpointKind") ?? ProviderChoices.defaultKind
        openAIUsesChatGPT = preferences.bool(forKey: "openAIUsesChatGPT")
        if let saved = modelChoices[.caption], saved.account == mainAccount, let model = saved.model {
            captionModel = CaptionModel(name: model, source: .user)
        } else {
            startOnOurCaptionModel()
        }
        criticKind = endpointKind
        criticModel = modelName
        customBaseURL = preferences.string(forKey: "vllmBaseURL") ?? ""
        preferences.removeObject(forKey: "podImage")
        volumeID = preferences.string(forKey: "volumeID") ?? ""
        sshPublicKey = preferences.string(forKey: PodSSH.preferenceKey) ?? ""
        requestBaseURL = ""
        criticRequestBaseURL = ""
        usingPodCaptioner = false
        useCritic = false
    }

    /// A new project starts with a connected account, rather than a previous project's temporary GPU.
    /// Keep a remembered API provider when its key is configured; otherwise prefer ChatGPT plan access, then
    /// another configured API provider, and finally a configured custom server. A plan the user chose is kept
    /// while it is signed out, so the sign-in message appears instead of a charge to a key (ADR-0002).
    func loadConnectedCaptionChoices() async {
        await chatGPT.load()
        guard !Task.isCancelled else { return }
        let planReady = chatGPTReady
        let configured = ProviderChoices.kinds.filter { kind in
            guard kind != "vllm" else { return false }
            if kind == "openai", openAIUsesChatGPT { return planReady }
            let account = String(kind.split(separator: "/").first ?? "")
            return (try? secrets.read(account))?.isBlank == false
        }
        let selected = if configured.contains(endpointKind) {
            endpointKind
        } else if planReady || openAIUsesChatGPT {
            "openai"
        } else {
            configured.first ?? (customBaseURL.isBlank ? ProviderChoices.defaultKind : "vllm")
        }
        let changedProvider = selected != endpointKind
        endpointKind = selected
        if selected == "openai", planReady,
           changedProvider || openAIUsesChatGPT || !configured.contains("openai") {
            openAIUsesChatGPT = true
            if chatGPT.availableModels.isEmpty { await chatGPT.refreshModels() }
            guard !Task.isCancelled else { return }
            if !chatGPT.availableModels.contains(where: { $0.slug == modelName }) { startOnOurCaptionModel() }
        } else if changedProvider || modelName.isBlank {
            startOnOurCaptionModel()
        }
        criticKind = endpointKind
        criticModel = modelName
    }

    /// "My cloud GPU / custom server" has one model choice, the one made on Captioning. It is also the model the
    /// cloud GPU's caption server starts, including the one kept running during training, so the GPU
    /// workspace follows it.
    func followSelfHostedModel() {
        let model = modelName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard endpointKind == "vllm", !model.isEmpty, gpu.captionModel != model else { return }
        gpu.captionModel = model
    }

    var projectUsesAnotherSelfHostedModel: Bool {
        !demoMode && endpointKind == "vllm" && project?.job.endpoints?.captioner.kind == "vllm"
            && modelName != ProviderChoices.defaultSelfHostedModel
    }

    /// Change only the saved caption model; custom endpoint and reviewer settings stay with the project.
    func useDefaultSelfHostedCaptionModel() {
        guard !busy, !editing, projectUsesAnotherSelfHostedModel, var project else { return }
        do {
            project.job.endpoints?.captioner.model = ProviderChoices.defaultSelfHostedModel
            try project.save()
            self.project = project
            modelName = ProviderChoices.defaultSelfHostedModel
            message = "Project caption model updated to the current default."
        } catch { errorMessage = Self.describe(error) }
    }

    /// The user picks another captioning provider, which starts on our model there. Opening a project sets
    /// `endpointKind` itself and keeps the project's model, so never call this for a changed `endpointKind`.
    func chooseCaptionProvider(_ kind: String) {
        guard kind != endpointKind else { return }
        endpointKind = kind
        startOnOurCaptionModel()
        if kind == "openai" { Task { await adoptChatGPTIfSignedIn() } }
    }

    /// The user picks another provider for the reviewer, like `chooseCaptionProvider(_:)`.
    func chooseCriticProvider(_ kind: String) {
        guard kind != criticKind else { return }
        criticKind = kind
        criticModel = defaultModel(for: kind, job: .captionReview)
        if kind == "openai" { Task { await adoptChatGPTIfSignedIn() } }
    }

    func applyJobChoices(_ job: Job) {
        if let endpoint = job.endpoints {
            endpointKind = endpoint.captioner.kind
            captionModel = CaptionModel(name: endpoint.captioner.model, source: .project)
            requestBaseURL = endpoint.captioner.baseURL ?? ""
            criticRequestBaseURL = endpoint.critic?.baseURL ?? ""
            outputMode = endpoint.captioner.outputMode
            concurrency = endpoint.captioner.concurrency
            useCritic = endpoint.critic != nil
            criticKind = endpoint.critic?.kind ?? endpointKind
            criticModel = endpoint.critic?.model ?? modelName
        }
        modelThinking = job.captionerThinking
        criticThinking = job.criticThinking
    }

    func endpoint(
        model: String? = nil,
        kind: String? = nil,
        account: ModelAccount? = nil,
        settings: JSONObject? = nil,
        thinking: ThinkingLevel? = nil,
        baseURL: String? = nil,
        outputMode: OutputMode? = nil,
        keys: (any KeyStore)? = nil,
        transport: any HTTPTransport = URLSessionTransport(),
        forShotPrompt: Bool = false
    ) throws -> ResolvedEndpoint {
        if demoMode { return ResolvedEndpoint(client: DemoModelClient(scenario: scenario)) }
        let choice = kind ?? endpointKind
        let selectedKind = forShotPrompt && choice == "chatgpt" ? "openai" : choice
        let selectedModel = model ?? modelName
        let targetURL = baseURL ?? vllmTargetURL
        // A job's own account decides plan or key. Neither ever stands in for the other.
        let usesChatGPT = account.map { $0 == .chatgpt }
            ?? (forShotPrompt ? choice == "chatgpt" : selectedKind == "openai" && openAIUsesChatGPT)
        let effort = thinking ?? modelThinking
        let spec = try EndpointSpec(
            kind: selectedKind,
            model: selectedModel,
            baseURL: selectedKind == "vllm" ? targetURL : nil,
            outputMode: forShotPrompt ? .native : outputMode ?? self.outputMode,
            settings: ProviderChoices.captionSettings(
                kind: selectedKind, model: selectedModel,
                settings: settings ?? project?.job.endpoints?.captioner.settings ?? [:]
            ),
            concurrency: concurrency
        )
        if usesChatGPT {
            let requestSettings = try RequestSettings(settings: spec.settings, thinking: effort)
            try ChatGPTModelClient.validate(settings: requestSettings, outputMode: spec.outputMode)
            guard let account = chatGPT.selectedAccount, account.isSignedIn, account.hasPlanPermission else {
                throw StudioError
                    .message("Log in with ChatGPT in Settings and allow use of your plan before captioning.")
            }
            guard chatGPT.availableModels.contains(where: { $0.slug == spec.model }) else {
                throw StudioError.message("Refresh the ChatGPT models on Captioning and choose one for this account.")
            }
            return ResolvedEndpoint(
                client: ChatGPTModelClient(
                    model: spec.model,
                    accessToken: chatGPT.tokenProvider(accountID: account.id),
                    onUsageLimit: { [weak self] error in
                        if !forShotPrompt { await self?.stopForChatGPTUsageLimit(error) }
                    },
                    prepareVideo: { data, mediaType in
                        try await ChatGPTClipSheet.prepare(data: data, mediaType: mediaType).content
                    }
                ),
                settings: requestSettings,
                outputMode: spec.outputMode,
                requested: spec.model,
                concurrency: spec.concurrency
            )
        }
        if selectedKind == "vllm", usingPodCaptioner, !forShotPrompt {
            if gpu.podImageRefused { throw StudioError.message(GPUWorkspace.refusedPodImageMessage) }
            guard let trustedURL = gpu.captionEndpoint,
                  !gpu.agentToken.isEmpty else {
                throw StudioError
                    .message("The cloud GPU you caption with is stopped or changed. Start its caption server again.")
            }
            return try Endpoints.resolve(
                spec,
                thinking: effort,
                keys: StaticKeyStore(
                    [.vllm: gpu.agentToken],
                    vllmBaseURL: trustedURL.absoluteString
                ),
                transport: gpu.serviceTransport(transport)
            )
        }
        return try Endpoints.resolve(
            spec,
            thinking: effort,
            keys: keys ?? keyStore,
            transport: transport
        )
    }

    /// The project's job with the current model choices, as job.yaml should store them. The caller
    /// writes it only when it differs from the saved job. A rented computer's caption server is
    /// temporary, so its URL is never stored: while it is in use the stored captioner stays as it was.
    func jobForCaptioning() throws -> Job {
        guard var job = project?.job else { throw StudioError.message("Open a project first.") }
        if !demoMode {
            let captioner = try usingPodCaptioner && endpointKind == "vllm"
                ? job.endpoints?.captioner ?? EndpointSpec(
                    kind: endpointKind, model: modelName, outputMode: outputMode, concurrency: concurrency
                )
                : EndpointSpec(
                    kind: endpointKind,
                    model: modelName,
                    baseURL: endpointKind == "vllm" ? vllmTargetURL : nil,
                    outputMode: outputMode,
                    settings: job.endpoints?.captioner.settings ?? [:],
                    concurrency: concurrency
                )
            let critic = useCritic ? try EndpointSpec(
                kind: criticKind,
                model: criticModel,
                baseURL: criticKind == "vllm" ? criticTargetURL : nil,
                settings: job.endpoints?.critic?.settings ?? [:]
            ) : nil
            job.endpoints = Endpoints(captioner: captioner, critic: critic)
        }
        job.captionerThinking = modelThinking
        job.criticThinking = criticThinking
        return job
    }
}

@MainActor
extension StudioSession {
    // MARK: Rented computer

    func useCurrentTrainingDataset() {
        gpu.repeatSourceRunID = ""
        if gpu.fittingDigest != nil { gpu.fittingDigest = nil }
        gpu.trainsFromPublishedDataset = false
        gpu.saveProjectRecord()
        updateTrainingProjectDefaults(preservingTrainer: true)
    }

    func updateTrainingProjectDefaults(preservingTrainer: Bool = false) {
        guard gpu.repeatSourceRunID.isEmpty else { return }
        gpu.triggerWords = project?.job.triggers.joined(separator: ",") ?? ""
        gpu.squareAugmentationAllowed = project?.job.concepts.isEmpty == false
            && project?.job.concepts.allSatisfy { $0.targetConcept == .style } == true
        gpu.conceptClassNouns = Dictionary(
            (project?.job.concepts ?? []).map { ($0.trigger, $0.classNoun) }, uniquingKeysWith: { first, _ in first }
        )
        gpu.profile = project?.job.profile ?? gpu.modelTable.defaultRow.captions.imageProfile
        gpu.datasetRevision = projectState.datasetRevision
        gpu.datasetContainsVideo = project?.images.contains { Sources.isVideo(Sources.suffix(of: $0.id)) } ?? false
        gpu.datasetItemCount = project?.images.count ?? 0
        gpu.datasetMedia = project.map { $0.trainingMedia(of: $0.images) }
        // A chosen model that already writes the project's caption profile stays chosen: LTX-2.3 and
        // LTX-2.5 share one, and the profile alone would resolve to the first of them.
        if !preservingTrainer, !gpu.trainingModelChosen, !gpu.hasRunningPod, !gpu.hasNativeRecipe,
           let row = gpu.exactModelRow, row.followsProjectProfile,
           ![row.captions.imageProfile, row.captions.videoProfile].contains(gpu.profile) {
            // The model picker's path, so the project's model arrives with that model's checkpoint,
            // precision and resolution defaults; an unchanged model keeps the values already edited.
            gpu.chooseTrainingModel(GPUWorkspace.projectModel(forProfile: gpu.profile))
        }
    }

    func configureGPU() {
        updateTrainingProjectDefaults()
        guard !demoMode else { return }
        do {
            let hub = try huggingFace.storedTokenConfiguration()
            try gpu.configure(
                runpodKey: keyStore.read("runpod") ?? "",
                hubToken: hub.manualToken,
                diagnosticsToken: keyStore.read("logfire") ?? "",
                imageName: podImageName,
                networkVolumeID: volumeID.isEmpty ? nil : volumeID,
                hubOAuthToken: hub.oauthToken,
                sshPublicKey: sshPublicKey
            )
            gpu.keepRenderToken()
        } catch { errorMessage = Self.describe(error) }
    }
}
