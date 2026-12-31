/// How one model is asked to think: by level, by a token budget, or not at all. The values come from the model
/// list; each client only knows how its own API spells them.
public struct ThinkingShape: Equatable, Sendable {
    public enum Ask: String, Sendable {
        case level, budget, never
    }

    static let scale = ["minimal", "low", "medium", "high", "xhigh", "max"]

    public let ask: Ask
    /// The levels the model accepts, lowest first. Empty when it takes none.
    let levels: [String]
    let budgets: [String: Int]
    /// The model refuses a request with its own temperature, top_p or top_k, thinking or not.
    let fixedSampling: Bool

    init(ask: Ask, levels: [String] = [], budgets: [String: Int] = [:], fixedSampling: Bool = false) {
        self.ask = ask
        self.fixedSampling = fixedSampling
        self.levels = Self.scale.filter(levels.contains)
        self.budgets = budgets
    }

    /// The accepted level closest to the one asked for, the lower on a tie. The highest setting in Studio
    /// asks for the most the model offers.
    func level(for requested: ThinkingLevel) -> String? {
        let name = Self.name(requested)
        if name == "xhigh", !levels.contains(name) { return levels.last }
        func distance(_ level: String) -> Int {
            abs((Self.scale.firstIndex(of: level) ?? 0) - (Self.scale.firstIndex(of: name) ?? 0))
        }
        return levels.min { distance($0) < distance($1) }
    }

    func budget(for requested: ThinkingLevel) -> Int? {
        budgets[Self.name(requested)]
    }

    private static func name(_ level: ThinkingLevel) -> String {
        level == .none ? "minimal" : level.rawValue
    }
}

/// What the list knows about one model on one account. nil means the model or its account is not described,
/// so the request keeps what the account's route supports.
public struct ModelTraits: Equatable, Sendable {
    public var takes: Set<ModelMedia>?
    public var thinking: ThinkingShape?

    public init(takes: Set<ModelMedia>? = nil, thinking: ThinkingShape? = nil) {
        self.takes = takes
        self.thinking = thinking
    }
}
