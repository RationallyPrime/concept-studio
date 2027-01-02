import Foundation

/// The JSON as written. A mistake in it refuses the whole list, so the tests find it before a request does.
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
        let smallNote: String?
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
        /// The facts a described job wants and how much of them, in characters. Both or neither.
        let facts: [String]?
        let limit: Int?
    }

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

    init(data: Data, instructions: (ModelJob) -> String?) throws {
        let file = try JSONDecoder().decode(ModelListFile.self, from: data)
        let shapes = try file.thinking.mapValues { thinking in
            guard let ask = ThinkingShape.Ask(rawValue: thinking.ask) else { throw Unusable(reason: "ask") }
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
        models = try Dictionary(uniqueKeysWithValues: file.models.map { id, model in
            try (id, Model(
                id: id, name: model.name, lab: model.lab, takes: Set(model.takes.compactMap(ModelMedia.init)),
                thinking: shape(model.thinking), gatewayIDs: model.ids ?? [:]
            ))
        })
        labs = try file.labs.mapValues { lab in
            guard lab.others["*"] != nil else { throw Unusable(reason: "lab \(lab.name)") }
            return try Lab(
                name: lab.name, steps: lab.steps, others: lab.others.mapValues(shape),
                othersThroughGateway: (lab.othersThroughGateway ?? [:]).mapValues(shape),
                smallNote: lab.smallNote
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
        briefs = try file.jobs.reduce(into: [:]) { briefs, entry in
            guard entry.value.facts != nil || entry.value.limit != nil else { return }
            guard let job = ModelJob(rawValue: entry.key), let limit = entry.value.limit, limit > 0,
                  let names = entry.value.facts, let text = instructions(job) else {
                throw Unusable(reason: "description of \(entry.key)")
            }
            let facts = names.compactMap(ModelFact.Kind.init)
            guard facts.count == names.count else { throw Unusable(reason: "facts of \(entry.key)") }
            briefs[job] = ModelBrief(job: job, instructions: text, facts: facts, limit: limit)
        }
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
}
