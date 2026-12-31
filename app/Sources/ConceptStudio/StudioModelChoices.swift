import ConceptCore
import Foundation

/// The user's model choices as they are saved, and the one move from what 1.0 to 1.3 saved.
enum SavedModelChoices {
    static let choicesKey = "modelChoices"
    static let tierKey = "modelTier"

    /// The starting models of 1.0 to 1.3, by endpoint kind. A saved model equal to one of these was never
    /// chosen by anyone, so it follows our picks from now on.
    private static let shipped: [String: Set<String>] = [
        "openrouter": ["google/gemini-3.8-flash", "google/gemini-helium"],
        "vercel": ["google/gemini-3.8-flash", "google/gemini-helium"],
        "google": ["gemini-3.8-flash", "gemini-helium"],
        "gateway/anthropic": ["claude-sonnet-4-6"],
        "anthropic": ["claude-sonnet-4-6"],
        "openai": ["gpt-5.2"],
        "vllm": [ProviderChoices.defaultSelfHostedModel],
    ]

    static func wasStartingModel(_ model: String, kind: String) -> Bool {
        shipped[kind]?.contains(model) == true
    }

    static func load(from preferences: UserDefaults) -> [ModelJob: ModelChoice] {
        if let data = preferences.data(forKey: choicesKey),
           let saved = try? JSONDecoder().decode([String: ModelChoice].self, from: data) {
            return Dictionary(uniqueKeysWithValues: saved.compactMap { key, choice in
                ModelJob(rawValue: key).map { ($0, choice) }
            })
        }
        let choices = fromReleasedSettings(preferences)
        save(choices, to: preferences)
        return choices
    }

    static func save(_ choices: [ModelJob: ModelChoice], to preferences: UserDefaults) {
        let named = Dictionary(uniqueKeysWithValues: choices.map { ($0.key.rawValue, $0.value) })
        guard let data = try? JSONEncoder().encode(named) else { return }
        preferences.set(data, forKey: choicesKey)
    }

    private static func fromReleasedSettings(_ preferences: UserDefaults) -> [ModelJob: ModelChoice] {
        func model(_ key: String, kind: String) -> String? {
            let saved = preferences.string(forKey: key)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return saved.isEmpty || wasStartingModel(saved, kind: kind) ? nil : saved
        }
        var choices: [ModelJob: ModelChoice] = [:]
        let kind = preferences.string(forKey: "endpointKind") ?? ProviderChoices.defaultKind
        if let chosen = model("modelName", kind: kind) {
            let plan = kind == "openai" && preferences.bool(forKey: "openAIUsesChatGPT")
            choices[.caption] = ModelChoice(account: plan ? .chatgpt : ModelAccount(rawValue: kind), model: chosen)
        }
        if let kind = preferences.string(forKey: "shotPromptProvider"), !kind.isBlank {
            let choice = ModelChoice(
                account: ModelAccount(rawValue: kind), model: model("shotPromptModel", kind: kind)
            )
            for job in ModelJob.promptModelJobs {
                choices[job] = choice
            }
        }
        return choices
    }
}

extension ModelJob {
    /// The jobs the Prompt model setting covers.
    static let promptModelJobs: [ModelJob] = [
        .writeShotPrompt, .checkWording, .directReveal, .stageScene, .nameTake, .reviewCut, .directorNote,
        .improvePicturePrompt,
    ]
}

/// The model captioning uses and who chose it. Only `user` is saved as a choice for the next project.
struct CaptionModel: Equatable {
    enum Source {
        /// Our pick when it was set. The pick can move on while a started project keeps this model.
        case ours
        case user
        /// The open project was captioned with it before.
        case project
    }

    var name = ""
    var source = Source.ours

    var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

/// The model list in use and what the user chose from it.
struct ModelSetup {
    let store: ModelListStore?
    var list: ModelList
    var tier: ModelTier
    var choices: [ModelJob: ModelChoice]

    init(store: ModelListStore?, preferences: UserDefaults) {
        self.store = store
        list = store?.current() ?? .bundled
        tier = preferences.string(forKey: SavedModelChoices.tierKey).flatMap(ModelTier.init) ?? .medium
        choices = SavedModelChoices.load(from: preferences)
    }
}

/// The account, model and thinking a job will use now.
struct JobModel: Equatable {
    let account: ModelAccount
    let model: String
    let thinking: ThinkingLevel
    /// The job has a choice of its own. Otherwise it goes to the account that captions.
    let hasOwnChoice: Bool

    var kind: String {
        account == .chatgpt ? "openai" : account.rawValue
    }
}

@MainActor
extension StudioSession {
    var models: ModelList {
        modelSetup.list
    }

    /// The user's own choice for a job. A job without one follows our picks.
    var modelChoices: [ModelJob: ModelChoice] {
        get { modelSetup.choices }
        set {
            guard newValue != modelSetup.choices else { return }
            modelSetup.choices = newValue
            SavedModelChoices.save(newValue, to: preferences)
        }
    }

    /// The account that captions, and answers every job without a choice of its own.
    var mainAccount: ModelAccount {
        account(forKind: endpointKind.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// OpenAI is two accounts: the ChatGPT plan while it is in use, else the API key.
    private func account(forKind kind: String) -> ModelAccount {
        kind == "openai" && openAIUsesChatGPT ? .chatgpt : ModelAccount(rawValue: kind)
    }

    /// Our model for `job` on `account`. Empty when there is none to recommend.
    func recommendedModel(for job: ModelJob, on account: ModelAccount) -> String {
        account == .ownServer ? gpu.captionModel : listed(job, on: account, override: nil)?.model ?? ""
    }

    /// The starting model when captioning or its reviewer moves to `kind`.
    func defaultModel(for kind: String, job: ModelJob = .caption) -> String {
        recommendedModel(for: job, on: account(forKind: kind))
    }

    private func listed(_ job: ModelJob, on account: ModelAccount, override: String?) -> ModelSelection? {
        let plan = chatGPT.availableModels.map(\.slug)
        return models.selection(
            for: job, account: account, tier: modelTier, override: override,
            offered: account == .chatgpt && !plan.isEmpty ? plan : nil
        )
    }

    /// The model `job` uses: its own choice, else our pick on the account that captions. A model the user chose
    /// for captioning also answers the jobs without a choice, as it did before each job could have one.
    func model(for job: ModelJob) -> JobModel {
        let own = modelChoices[job]
        let account = own?.account ?? mainAccount
        let captioning = captionModel.trimmedName
        let follows = own == nil && (account == .ownServer || captioning.isEmpty || captionModelIsChosen)
        let chosen = follows ? captioning : own?.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let blank = follows && captioning.isEmpty
        let selection = blank ? nil : listed(job, on: account, override: chosen)
        return JobModel(
            account: account,
            model: blank ? "" : selection?.model ?? recommendedModel(for: job, on: account),
            thinking: selection?.thinking ?? .none, hasOwnChoice: own != nil
        )
    }

    private var captionModelIsChosen: Bool {
        switch captionModel.source {
        case .ours: return false
        case .user: return true
        case .project:
            let model = captionModel.trimmedName
            if modelChoices[.caption] == ModelChoice(account: mainAccount, model: model) { return true }
            // Any pick of ours, old or new, that the project was captioned with.
            return !SavedModelChoices.wasStartingModel(model, kind: endpointKind)
                && !models.picks(for: .caption, account: mainAccount).contains(model)
                && models.traits(for: model, on: mainAccount).takes == nil
        }
    }

    /// The model captioning uses. Setting it is the user's choice, unless they return to our pick.
    var modelName: String {
        get { captionModel.name }
        set {
            guard newValue != captionModel.name else { return }
            let isOurs = newValue == defaultModel(for: endpointKind)
            captionModel = CaptionModel(name: newValue, source: isOurs ? .ours : .user)
        }
    }

    /// Captioning uses our pick for the provider and plan in use.
    func startOnOurCaptionModel() {
        captionModel = CaptionModel(name: defaultModel(for: endpointKind), source: .ours)
    }

    /// Keeps the caption model for the next project. Our own pick is not written down, so it stays current, and
    /// a project that merely kept its model does not make that model everybody's. The cloud GPU remembers the
    /// self-hosted model itself.
    func rememberCaptionModel() {
        switch captionModel.source {
        case .project: return
        case .ours: modelChoices[.caption] = nil
        case .user:
            let account = mainAccount, model = captionModel.trimmedName
            modelChoices[.caption] = model.isEmpty || account == .ownServer
                ? nil : ModelChoice(account: account, model: model)
        }
    }

    /// Small, medium or large for every job without a model of its own.
    var modelTier: ModelTier {
        get { modelSetup.tier }
        set {
            movingToPicks { modelSetup.tier = newValue }
            preferences.set(newValue.rawValue, forKey: SavedModelChoices.tierKey)
        }
    }

    /// Reads the newest list. Called once when the app opens; a failure leaves the current list in place.
    func refreshModelList() async {
        guard let store = modelSetup.store else { return }
        let latest = await store.refresh()
        guard latest.revision > models.revision else { return }
        movingToPicks { modelSetup.list = latest }
    }

    /// Captioning follows a changed pick only while nothing has been captioned with the old one.
    private func movingToPicks(_ change: () -> Void) {
        let critic = defaultModel(for: criticKind, job: .captionReview)
        change()
        guard project?.job.endpoints == nil else { return }
        if captionModel.source == .ours { startOnOurCaptionModel() }
        if criticModel == critic { criticModel = defaultModel(for: criticKind, job: .captionReview) }
    }

    // MARK: The Prompt model setting

    /// Empty while shot prompts use the account that captions.
    var shotPromptProvider: String {
        get { modelChoices[.writeShotPrompt]?.account.rawValue ?? "" }
        set {
            let choice = newValue.isBlank ? nil : ModelChoice(account: ModelAccount(rawValue: newValue))
            setPromptModelChoice(choice)
        }
    }

    /// Our pick for writing shot prompts until the user enters another. Then that model does every film job.
    var shotPromptModel: String {
        get {
            guard let choice = modelChoices[.writeShotPrompt] else { return "" }
            return choice.model ?? recommendedModel(for: .writeShotPrompt, on: choice.account)
        }
        set {
            guard var choice = modelChoices[.writeShotPrompt] else { return }
            let recommended = recommendedModel(for: .writeShotPrompt, on: choice.account)
            choice.model = newValue.isBlank || newValue == recommended ? nil : newValue
            setPromptModelChoice(choice)
        }
    }

    private func setPromptModelChoice(_ choice: ModelChoice?) {
        for job in ModelJob.promptModelJobs {
            modelChoices[job] = choice
        }
    }

    // MARK: Asking

    /// The endpoint for a job that uses the captioning setup. Captioning itself uses `endpoint()`, which keeps
    /// the project's model.
    func endpoint(
        for job: ModelJob,
        settings: JSONObject? = nil,
        baseURL: String? = nil,
        transport: any HTTPTransport = URLSessionTransport()
    ) throws -> ResolvedEndpoint {
        let choice = model(for: job)
        // Request settings and output mode were set for the project's captioner. Another model starts clean.
        let isCaptioner = choice.account == mainAccount && choice.model == modelName
        return try endpoint(
            model: choice.model, kind: choice.kind, account: choice.account,
            settings: settings ?? (isCaptioner ? nil : [:]),
            thinking: modelThinking == .none ? choice.thinking : modelThinking,
            baseURL: baseURL, outputMode: isCaptioner ? nil : .native, transport: transport
        )
    }
}
