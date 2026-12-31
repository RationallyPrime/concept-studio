import Foundation

/// The JSON as written. Fields and jobs this build does not know are ignored, because older apps read the
/// newest list. Anything this build needs and cannot use refuses the whole list, so a request never meets half
/// of one.
private struct ModelListFile: Decodable {
    struct Thinking: Decodable {
        let ask: String
        let levels: [String]?
        let budgets: [String: Int]?
        let fixedSampling: Bool?
    }

    struct Lab: Decodable {
        let name: String
        let steps: [String]
        let others: [String: String]
        let othersThroughGateway: [String: String]?
    }

    struct Model: Decodable {
        let lab: String
        let name: String
        let takes: [String]
        let thinking: String
        let ids: [String: String]?
    }

    struct Job: Decodable {
        let pick: String
        let think: String?
        /// Picks that differ from the group, by account or lab. An account beats its lab.
        let except: [String: String]?
    }

    let format: Int
    let revision: Int
    let thinking: [String: Thinking]
    let labs: [String: Lab]
    let models: [String: Model]
    let gateways: [String: String]
    let picks: [String: [String: String]]
    let jobs: [String: Job]
}

extension ModelList {
    struct Unusable: Error, Equatable {
        let reason: String
    }

    private static let labKeys = ["anthropic", "google", "meta", "openai", "xai"]
    private static let gatewayAccounts = [ModelAccount.openrouter, .vercel]

    init(data: Data) throws {
        let file = try JSONDecoder().decode(ModelListFile.self, from: data)
        guard file.format == Self.format, file.revision > 0 else { throw Unusable(reason: "format") }
        let shapes = try file.thinking.mapValues { thinking in
            // A way of asking that this build does not know is left out of the request.
            let ask = ThinkingShape.Ask(rawValue: thinking.ask) ?? .never
            let budgets = thinking.budgets ?? [:]
            if ask == .budget {
                guard ["minimal", "low", "medium", "high", "xhigh"].allSatisfy({ (budgets[$0] ?? 0) > 0 }) else {
                    throw Unusable(reason: "budgets")
                }
            }
            return ThinkingShape(
                ask: ask, levels: thinking.levels ?? [], budgets: budgets,
                fixedSampling: thinking.fixedSampling ?? false
            )
        }
        func shape(_ name: String) throws -> ThinkingShape {
            guard let shape = shapes[name] else { throw Unusable(reason: "thinking \(name)") }
            return shape
        }
        revision = file.revision
        models = try Dictionary(uniqueKeysWithValues: file.models.map { id, model in
            guard Self.isModelName(id, onGateway: false),
                  (model.ids ?? [:]).values.allSatisfy({ Self.isModelName($0, onGateway: true) }) else {
                throw Unusable(reason: "model \(id)")
            }
            return try (id, Model(
                id: id, name: model.name, lab: model.lab, takes: Set(model.takes.compactMap(ModelMedia.init)),
                thinking: shape(model.thinking), gatewayIDs: model.ids ?? [:]
            ))
        })
        labs = try file.labs.mapValues { lab in
            guard lab.others["*"] != nil else { throw Unusable(reason: "lab \(lab.name)") }
            return try Lab(
                name: lab.name, steps: lab.steps, others: lab.others.mapValues(shape),
                othersThroughGateway: (lab.othersThroughGateway ?? [:]).mapValues(shape)
            )
        }
        gateways = file.gateways
        jobs = try Dictionary(uniqueKeysWithValues: ModelJob.allCases.filter(\.isChosenFromList).map { job in
            guard let entry = file.jobs[job.rawValue], let group = file.picks[entry.pick] else {
                throw Unusable(reason: "job \(job.rawValue)")
            }
            return (job, Job(
                picks: group.merging(entry.except ?? [:]) { _, exception in exception },
                think: entry.think.flatMap(ThinkingLevel.init)
            ))
        })
        try check()
    }

    /// Every job must have a pick this build can send, at every lab and through every gateway.
    private func check() throws {
        for key in Self.labKeys {
            guard let steps = labs[key]?.steps, !steps.isEmpty,
                  steps.allSatisfy({ models[$0]?.lab == key }) else { throw Unusable(reason: "steps \(key)") }
        }
        let accounts = Self.labKeys.map(ModelAccount.init) + [.chatgpt] + Self.gatewayAccounts
        for job in jobs.keys {
            for account in accounts {
                let lab = account.lab ?? gateways[account.rawValue]
                let pick = jobs[job]?.picks[account.rawValue] ?? lab.flatMap { jobs[job]?.picks[$0] }
                guard let pick, let model = models[pick], account.lab == nil || model.lab == account.lab,
                      model.takes.contains(.pictures), model.id(on: account) != nil else {
                    throw Unusable(reason: "\(job.rawValue) on \(account.rawValue)")
                }
            }
        }
    }

    /// A model name goes into a request body and, for Gemini, into the address. Only plain names are accepted.
    private static func isModelName(_ name: String, onGateway: Bool) -> Bool {
        let part = "[a-z0-9]+([.-][a-z0-9]+)*"
        let pattern = onGateway ? "\(part)/\(part)" : part
        return name.range(of: "\\A(?:\(pattern))\\z", options: .regularExpression) != nil
    }
}
