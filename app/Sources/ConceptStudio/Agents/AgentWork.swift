import Foundation

/// A paid job an AI app asks for. Its fields are controls a person has for the same job, and one left out keeps what
/// the film or Studio already has.
struct AgentWork: Codable, Equatable {
    enum Kind: String, Codable, CaseIterable {
        case take, refpack, picture, voice, training
    }

    let kind: Kind
    /// The shot of a take, or the World entry a RefPack or voice belongs to, as the reading tools name it.
    var at: String?
    /// A GPU by the name or ID a dry run gives.
    var gpu: String?
    var speed: String?
    var megapixels: Double?
    /// The words of a picture.
    var prompt: String?
    /// Who and what is in a picture, by their addresses.
    var cast: [String]?
    var shape: String?
    var count: Int?
    /// What a voice says and how, when it isn't what the character's casting already holds.
    var lines: [String]?
    var direction: String?
    var voice: String?

    /// A field that belongs to another kind of job is a mistake worth hearing about before money is spent.
    func requireOnlyItsOwnFields() throws {
        let given: [(name: String, kinds: [Kind], isSet: Bool)] = [
            ("at", [.take, .refpack, .voice], at != nil), ("gpu", [.take, .training], gpu != nil),
            ("speed", [.take], speed != nil), ("megapixels", [.take], megapixels != nil),
            ("prompt", [.picture], prompt != nil), ("cast", [.picture], cast != nil),
            ("shape", [.picture], shape != nil), ("count", [.picture], count != nil),
            ("lines", [.voice], lines != nil), ("direction", [.voice], direction != nil),
            ("voice", [.voice], voice != nil),
        ]
        guard let stray = given.first(where: { $0.isSet && !$0.kinds.contains(kind) }) else { return }
        throw StudioError.message("“\(stray.name)” doesn’t belong to a \(kind.rawValue) job. Nothing was started.")
    }

    func shot() throws -> (scene: String, shot: String) {
        guard let at, case let .shotText(scene, shot) = FilmPart(address: at + "/text") else {
            throw StudioError.message("Give the shot’s address as “at”, like scenes/<scene>/shots/<shot>.")
        }
        return (scene, shot)
    }

    static func worldItem(_ address: String?) throws -> UUID {
        guard let address, case let .entry(id) = FilmPart(address: address) else {
            throw StudioError.message("Give an address from Cast & World, like world/<id>.")
        }
        return id
    }
}

/// A job checked and priced. Nothing has been sent or held for it yet.
struct PreparedAgentJob {
    let job: AgentJob
    /// What is being made, by its address in the film when it has one before it is finished.
    var result: String?
    /// What the work asks of a GPU, in words.
    var needs: String?
    var gpus: [JobGPU] = []
    /// What goes to Hugging Face first, in words.
    var uploads: String?
    /// Whether it runs on the rented GPU, whose idle stop then waits for it.
    var usesPod = false
    let run: @MainActor () async throws -> Double?
}

/// One GPU that could do the work, with what Studio knows about it. An empty field is something nobody has measured.
struct JobGPU: Encodable, Equatable {
    /// What to give as “gpu” to choose it.
    let gpu: String
    let memoryGB: Int?
    let usdPerHour: Double?
    let stock: String?
    /// Why it can't do this work, or nil when it can.
    let cannot: String?
    let secondsExpected: Int?
    let speedNote: String
    /// The most the job can cost on it.
    let mostUSD: Double?
}

/// What a dry run answers.
struct AgentQuoteReport: Encodable {
    let job: AgentWork.Kind
    let title: String
    let mostUSD: Double
    let needs: String?
    let gpus: [JobGPU]
    /// What the job would put in the director's private Hugging Face dataset before it runs.
    let uploads: String?
    let next = "Nothing was started and nothing is held back. Call start_job again with a budget to start it."
}

/// What starting a job answers, at once.
struct AgentStartReport: Encodable {
    let job: UUID
    let title: String
    let at: String?
    let heldBackUSD: Double
    let budgetLeftUSD: Double
    let next: String

    init(_ prepared: PreparedAgentJob, budget: AgentBudget?) {
        job = prepared.job.id
        title = prepared.job.title
        at = prepared.result
        heldBackUSD = prepared.job.most.dollars
        budgetLeftUSD = max(0, budget?.left ?? 0)
        next = "It is running in Studio. "
            +
            (prepared
                .result == nil ? "The director sees what it makes there. " : "What it makes appears at this address. ")
            + "Call request_budget with the budget ID to see whether it ended, what it cost and why it failed."
    }
}
