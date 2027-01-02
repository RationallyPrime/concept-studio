import Foundation

/// Our picks, what each model can do and what each described job reads, from `ModelList.json`. The file has no
/// field for a host, a key or a billing route, and `ModelAccount` decides those.
public struct ModelList: Sendable {
    public struct Model: Equatable, Sendable {
        /// The name the lab's own API uses.
        public let id: String
        public let name: String
        public let lab: String
        public let takes: Set<ModelMedia>
        let thinking: ThinkingShape
        /// Names on gateways that carry several labs, by account.
        let gatewayIDs: [String: String]

        public func id(on account: ModelAccount) -> String? {
            account.lab == nil ? gatewayIDs[account.rawValue] : id
        }
    }

    struct Lab {
        let name: String
        /// Cheapest first.
        let steps: [String]
        /// Models a user may type that we do not pick, by exact name or by a start that ends in `*`.
        let others: [String: ThinkingShape]
        let othersThroughGateway: [String: ThinkingShape]
        /// What the size setting's Small means here, when a smaller model isn't what a person would expect.
        let smallNote: String?
    }

    struct Job {
        let picks: [String: String]
        let think: ThinkingLevel?
    }

    let labs: [String: Lab]
    let models: [String: Model]
    let gateways: [String: String]
    let jobs: [ModelJob: Job]
    /// The jobs that are described rather than programmed.
    let briefs: [ModelJob: ModelBrief]

    /// The list comes with the app, so every model in it was added together with the code that asks it.
    public static let bundled: ModelList = {
        guard let url = Bundle.module.url(forResource: "ModelList", withExtension: "json"),
              let data = try? Data(contentsOf: url),
              let list = try? ModelList(data: data, instructions: Self.instructions) else {
            preconditionFailure("The app was built without a usable model list.")
        }
        return list
    }()

    private static func instructions(for job: ModelJob) -> String? {
        Bundle.module.url(forResource: job.rawValue, withExtension: "md", subdirectory: "JobInstructions")
            .flatMap { try? String(contentsOf: $0, encoding: .utf8) }
    }

    /// What `job` is told and what it reads. Nil for a job that still puts its own request together.
    public func brief(for job: ModelJob) -> ModelBrief? {
        briefs[job]
    }

    // MARK: Choosing

    /// The one rule that chooses a model. The user's own model always wins. Otherwise it is our pick for the job
    /// at the account's lab, moved by the tier and staying put where the lab has no further step.
    ///
    /// `offered` is what a plan includes, best first. A pick the plan lacks moves to the nearest step it has,
    /// then to the plan's first model. The account never changes here. nil means there is nothing to choose:
    /// the user's own server, or a job with a setting of its own.
    public func selection(
        for job: ModelJob,
        account: ModelAccount,
        tier: ModelTier = .medium,
        override: String? = nil,
        offered: [String]? = nil
    ) -> ModelSelection? {
        let think = jobs[job]?.think ?? .none
        if let override, !override.isEmpty {
            let listed = traits(for: override, on: account).takes != nil
            return ModelSelection(model: override, thinking: listed ? think : .none)
        }
        guard let pick = pick(for: job, account: account) else { return nil }
        let steps = labs[pick.lab]?.steps ?? []
        let start = steps.firstIndex(of: pick.id)
        let wanted = start.map { index in
            switch tier {
            case .small: max(index - 1, 0)
            case .medium: index
            case .large: min(index + 1, steps.count - 1)
            }
        }
        let ids = steps.compactMap { models[$0]?.id(on: account) }
        guard let wanted, ids.count == steps.count else {
            return pick.id(on: account).map { ModelSelection(model: $0, thinking: think) }
        }
        guard let offered else { return ModelSelection(model: ids[wanted], thinking: think) }
        let nearest = ids.indices.filter { offered.contains(ids[$0]) }
            .min { abs($0 - wanted) < abs($1 - wanted) }
        if let nearest { return ModelSelection(model: ids[nearest], thinking: think) }
        return offered.first.map { ModelSelection(model: $0, thinking: .none) }
    }

    /// The models we describe that the account can reach, for a menu: cheapest first within each lab.
    public func models(on account: ModelAccount) -> [Model] {
        guard account != .ownServer else { return [] }
        return labs.keys.sorted().filter { account.lab == nil || account.lab == $0 }
            .flatMap { labs[$0]?.steps ?? [] }
            .compactMap { models[$0] }.filter { $0.id(on: account) != nil }
    }

    /// Every model we would choose by ourselves for `job` on `account`, whatever the tier.
    public func picks(for job: ModelJob, account: ModelAccount) -> Set<String> {
        Set(ModelTier.allCases.compactMap { selection(for: job, account: account, tier: $0)?.model })
    }

    /// What to tell someone whose size setting changes nothing, or something unexpected, on `account`.
    public func sizeNote(_ tier: ModelTier, on account: ModelAccount) -> String? {
        guard tier != .medium, let key = account.lab ?? gateways[account.rawValue], let lab = labs[key],
              let medium = selection(for: .caption, account: account) else { return nil }
        if selection(for: .caption, account: account, tier: tier) == medium {
            let size = tier == .small ? "smaller" : "larger"
            return "\(lab.name) has no \(size) model, so most jobs use the same one as Medium."
        }
        return tier == .small ? lab.smallNote : nil
    }

    // MARK: What a model can do

    /// The lab's own name for `model`, or the text itself when we don't list it.
    public func name(of model: String, on account: ModelAccount) -> String {
        let known = account.lab == nil
            ? models.values.first { $0.gatewayIDs[account.rawValue] == model } : models[model]
        return known?.name ?? model
    }

    /// Whether a clip reaches `model` as numbered still frames without its sound, not as video. Claude, GPT and
    /// Grok read stills; so does any model on a gateway that can't carry video to it.
    public func seesFrames(_ model: String, on account: ModelAccount) -> Bool {
        if account == .ownServer { return false }
        let watches = traits(for: model, on: account).takes?.contains(.clips)
        if account == .openrouter { return watches == false }
        if account.lab == "google" || account.lab == "meta" { return watches == false }
        return true
    }

    public func traits(for model: String, on account: ModelAccount) -> ModelTraits {
        guard let labKey = account.lab else {
            let known = models.values.first { $0.gatewayIDs[account.rawValue] == model }
            return ModelTraits(takes: known?.takes, thinking: known?.thinking)
        }
        if let known = models[model], known.lab == labKey {
            return ModelTraits(takes: known.takes, thinking: known.thinking)
        }
        guard let lab = labs[labKey] else { return ModelTraits() }
        let gateway = account.isPydanticGateway ? Self.closest(to: model, in: lab.othersThroughGateway) : nil
        return ModelTraits(thinking: gateway ?? Self.closest(to: model, in: lab.others))
    }

    private static func closest(to model: String, in table: [String: ThinkingShape]) -> ThinkingShape? {
        if let exact = table[model] { return exact }
        let match = table.keys.filter { $0.hasSuffix("*") && model.hasPrefix($0.dropLast()) }
            .max { $0.count < $1.count }
        return match.flatMap { table[$0] }
    }

    private func pick(for job: ModelJob, account: ModelAccount) -> Model? {
        guard let picks = jobs[job]?.picks,
              let lab = account.lab ?? gateways[account.rawValue] else { return nil }
        return (picks[account.rawValue] ?? picks[lab]).flatMap { models[$0] }
    }
}

/// The model to ask and how hard to ask it to think. `.none` leaves thinking to the model.
public struct ModelSelection: Equatable, Sendable {
    public let model: String
    public let thinking: ThinkingLevel
}
