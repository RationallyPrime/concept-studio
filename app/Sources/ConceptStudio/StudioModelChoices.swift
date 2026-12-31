import ConceptCore
import Foundation

/// The user's model choices as they are saved. Nothing else remembers which model does a job.
enum SavedModelChoices {
    static let choicesKey = "modelChoices"
    static let tierKey = "modelTier"
    static let accountKey = "modelAccount"
    /// Whether work a project stores as `openai` last went to the ChatGPT plan or to an API key.
    static let planKey = "openAIUsesChatGPT"

    static func load(from preferences: UserDefaults) -> [ModelJob: ModelChoice] {
        guard let data = preferences.data(forKey: choicesKey),
              let saved = try? JSONDecoder().decode([String: ModelChoice].self, from: data) else { return [:] }
        return Dictionary(uniqueKeysWithValues: saved.compactMap { key, choice in
            ModelJob(rawValue: key).map { ($0, choice) }
        })
    }

    static func save(_ choices: [ModelJob: ModelChoice], to preferences: UserDefaults) {
        let named = Dictionary(uniqueKeysWithValues: choices.map { ($0.key.rawValue, $0.value) })
        guard let data = try? JSONEncoder().encode(named) else { return }
        preferences.set(data, forKey: choicesKey)
    }
}

extension ModelAccount {
    /// The endpoint kind a job file stores. A ChatGPT plan and an OpenAI key are both `openai` there.
    var endpointKind: String {
        self == .chatgpt ? Self.openai.rawValue : rawValue
    }

    var isOpenAI: Bool {
        self == .openai || self == .chatgpt
    }

    /// The name its key is saved under. A plan has no key, and every Pydantic Gateway route shares one.
    var keyName: String? {
        if self == .chatgpt { return nil }
        return rawValue.hasPrefix("gateway/") ? "gateway" : rawValue
    }
}

/// The model captioning uses in the open work, and who chose it.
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

/// What the user chose under Models in Settings.
struct ModelSetup {
    var tier: ModelTier
    /// The account that does every job without an account of its own. nil until one is chosen or connected.
    var account: ModelAccount?
    var choices: [ModelJob: ModelChoice]

    init(preferences: UserDefaults) {
        tier = preferences.string(forKey: SavedModelChoices.tierKey).flatMap(ModelTier.init) ?? .medium
        account = preferences.string(forKey: SavedModelChoices.accountKey).map(ModelAccount.init)
        choices = SavedModelChoices.load(from: preferences)
    }
}

/// The account, model and thinking a job will use now.
struct JobModel: Equatable {
    let account: ModelAccount
    let model: String
    let thinking: ThinkingLevel

    var kind: String {
        account.endpointKind
    }
}

@MainActor
extension StudioSession {
    var models: ModelList {
        .bundled
    }

    var modelChoices: [ModelJob: ModelChoice] {
        get { modelSetup.choices }
        set {
            guard newValue != modelSetup.choices else { return }
            modelSetup.choices = newValue
            SavedModelChoices.save(newValue, to: preferences)
        }
    }

    // MARK: Accounts

    /// Its own setting: opening a training project never changes it.
    var mainAccount: ModelAccount {
        get { modelSetup.account ?? ModelAccount(rawValue: ProviderChoices.defaultKind) }
        set {
            let was = mainAccount
            modelSetup.account = newValue
            preferences.set(newValue.rawValue, forKey: SavedModelChoices.accountKey)
            if newValue != was { followSavedModels() }
        }
    }

    /// The first account a person connects does every job until they choose another.
    func adoptAccount(_ account: ModelAccount) {
        if modelSetup.account == nil { mainAccount = account }
    }

    /// OpenAI is two accounts: the ChatGPT plan while it is in use, else the API key.
    private func account(forKind kind: String) -> ModelAccount {
        kind == ModelAccount.openai.rawValue && openAIUsesChatGPT ? .chatgpt : ModelAccount(rawValue: kind)
    }

    var captionerAccount: ModelAccount {
        account(forKind: endpointKind.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// The reviewer's own choice of plan or key stands, whichever of the two the captioner uses.
    var reviewerAccount: ModelAccount {
        guard criticKind == ModelAccount.openai.rawValue else { return ModelAccount(rawValue: criticKind) }
        let saved = model(for: .captionReview).account
        return saved.isOpenAI ? saved : account(forKind: criticKind)
    }

    /// Plan or key for `openai` work. A plan the user named is never traded for a key.
    private var usesPlanForOpenAI: Bool {
        let named = [modelChoices[.caption]?.account, modelSetup.account].compactMap(\.self).first(where: \.isOpenAI)
        return named.map { $0 == .chatgpt } ?? preferences.bool(forKey: SavedModelChoices.planKey)
    }

    /// The name of the account that work stored as `kind` goes to now.
    func accountTitle(forKind kind: String) -> String {
        ProviderChoices.title(account(forKind: kind))
    }

    // MARK: Asking the list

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

    /// The model `job` uses: its own account and model, else our pick on the main account.
    func model(for job: ModelJob) -> JobModel {
        let own = modelChoices[job]
        let account = own?.account ?? mainAccount
        let typed = own?.model?.trimmingCharacters(in: .whitespacesAndNewlines)
        let selection = listed(job, on: account, override: typed)
        return JobModel(
            account: account,
            model: selection?.model ?? recommendedModel(for: job, on: account),
            thinking: selection?.thinking ?? .none
        )
    }

    /// Who does `job` and who is billed, for the line beside the button that starts it.
    func providerNotice(for job: ModelJob) -> String {
        switch model(for: job).account {
        case .chatgpt: "Uses your ChatGPT plan."
        case .ownServer:
            usingPodCaptioner ? "Uses the captioning server on your rented cloud GPU."
                : "Uses your configured captioning server."
        case let account: "Uses \(ProviderChoices.title(account)) and may spend account credits."
        }
    }

    // MARK: Choosing

    /// nil gives the job back to the main account. An account of its own starts on our pick there.
    func chooseAccount(_ account: ModelAccount?, for job: ModelJob) {
        modelChoices[job] = account.map { ModelChoice(account: $0) }
        if job == .caption || job == .captionReview { followSavedModels() }
    }

    /// Our own pick is not written down, so it stays current. A blank name is someone still typing.
    func chooseModel(_ name: String, for job: ModelJob) {
        let account = model(for: job).account
        let ours = name == recommendedModel(for: job, on: account)
        modelChoices[job] = ours && account == mainAccount
            ? nil : ModelChoice(account: account, model: ours ? nil : name)
        if job == .caption || job == .captionReview { followSavedModels() }
    }

    /// Small, medium or large for every job without a model of its own.
    var modelTier: ModelTier {
        get { modelSetup.tier }
        set {
            movingToPicks { modelSetup.tier = newValue }
            preferences.set(newValue.rawValue, forKey: SavedModelChoices.tierKey)
        }
    }

    // MARK: The open work

    /// Puts the saved choices for captioning and its reviewer on the open work. A started project keeps its own.
    func followSavedModels() {
        guard !demoMode, !busy, project?.job.endpoints == nil, !usingPodCaptioner else { return }
        applySavedModelChoices()
    }

    func applySavedModelChoices() {
        let saved = modelChoices[.caption]
        let account = saved?.account ?? mainAccount
        openAIUsesChatGPT = usesPlanForOpenAI
        endpointKind = account.endpointKind
        if let name = saved?.model, !name.isBlank {
            captionModel = CaptionModel(name: name, source: .user)
        } else {
            startOnOurCaptionModel()
        }
        let reviewer = model(for: .captionReview)
        criticKind = reviewer.kind
        criticModel = reviewer.model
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

    /// Captioning uses our pick for the account in use.
    func startOnOurCaptionModel() {
        captionModel = CaptionModel(name: defaultModel(for: endpointKind), source: .ours)
    }

    /// The user picks another captioning account on Captions, which starts on our model there. Opening a project
    /// sets `endpointKind` itself and keeps the project's model.
    func chooseCaptionAccount(_ account: ModelAccount) {
        guard account != captionerAccount else { return }
        if account.isOpenAI { openAIUsesChatGPT = account == .chatgpt }
        endpointKind = account.endpointKind
        startOnOurCaptionModel()
    }

    func chooseCriticAccount(_ account: ModelAccount) {
        guard account != reviewerAccount else { return }
        criticKind = account.endpointKind
        criticModel = recommendedModel(for: .captionReview, on: account)
        rememberReviewer(on: account, model: nil)
    }

    func chooseCriticModel(_ name: String) {
        guard name != criticModel else { return }
        let account = reviewerAccount
        criticModel = name
        let ours = name.isBlank || name == recommendedModel(for: .captionReview, on: account)
        rememberReviewer(on: account, model: ours || account == .ownServer ? nil : name)
    }

    private func rememberReviewer(on account: ModelAccount, model: String?) {
        guard !demoMode else { return }
        modelChoices[.captionReview] = model == nil && account == mainAccount
            ? nil : ModelChoice(account: account, model: model)
    }

    /// Keeps the captioning choice for the next project. Our own pick is not written down, so it stays current,
    /// and a project that merely kept its model does not make that model everybody's. The cloud GPU remembers
    /// the self-hosted model itself.
    func rememberCaptionModel() {
        guard captionModel.source != .project else { return }
        let account = captionerAccount, typed = captionModel.trimmedName
        let name = captionModel.source == .user && account != .ownServer && !typed.isEmpty ? typed : nil
        modelChoices[.caption] = name == nil && account == mainAccount
            ? nil : ModelChoice(account: account, model: name)
    }

    /// Captioning follows a changed pick only while nothing has been captioned with the old one.
    private func movingToPicks(_ change: () -> Void) {
        let critic = defaultModel(for: criticKind, job: .captionReview)
        change()
        guard project?.job.endpoints == nil else { return }
        if captionModel.source == .ours { startOnOurCaptionModel() }
        if criticModel == critic { criticModel = defaultModel(for: criticKind, job: .captionReview) }
    }

    // MARK: Asking

    /// The endpoint for a job other than captioning, which uses `endpoint()` and keeps the project's model.
    func endpoint(
        for job: ModelJob,
        settings: JSONObject? = nil,
        baseURL: String? = nil,
        transport: any HTTPTransport = URLSessionTransport()
    ) throws -> ResolvedEndpoint {
        let choice = model(for: job)
        // Request settings and output mode were set for the project's captioner. Another model starts clean.
        let isCaptioner = choice.account == captionerAccount && choice.model == modelName
        let server = !isCaptioner && choice.account == .ownServer && !customBaseURL.isBlank ? customBaseURL : nil
        return try endpoint(
            model: choice.model, kind: choice.kind, account: choice.account,
            settings: settings ?? (isCaptioner ? nil : [:]),
            thinking: modelThinking == .none ? choice.thinking : modelThinking,
            baseURL: baseURL ?? server, outputMode: isCaptioner ? nil : .native, transport: transport
        )
    }
}
