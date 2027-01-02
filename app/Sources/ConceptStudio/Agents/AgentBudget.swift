import ConceptCore
import Foundation

/// Money a person lets an AI app use for one task in one film.
struct AgentBudget: Codable, Equatable, Identifiable {
    enum State: String, Codable {
        case waiting, approved, declined, ended
    }

    /// One job's claim on the money: the most it can cost, then what it is estimated to have cost.
    struct Spending: Codable, Equatable, Identifiable {
        let id: UUID
        let kind: AgentJob.Kind
        let title: String
        let most: Double
        var cost: Double?
        /// Why it failed, or nil. Some jobs fail before the film has anything to show for them.
        var problem: String?
    }

    let id: UUID
    /// The film as the connector names it (`StudioConnector.id(for:)`).
    let film: String
    let filmName: String
    /// What the AI app calls itself. Nothing checks it.
    let app: String?
    let task: String
    let amount: Double
    let asked: Date
    var state = State.waiting
    var spending: [Spending] = []

    var held: Double {
        spending.filter { $0.cost == nil }.reduce(0) { $0 + $1.most }
    }

    var spent: Double {
        spending.compactMap(\.cost).reduce(0, +)
    }

    /// Below zero when a job cost more than it could have by its own quote.
    var left: Double {
        amount - spent - held
    }

    /// Ending a budget leaves the jobs it already paid for running.
    var isOpen: Bool {
        state == .waiting || state == .approved || (state == .ended && held > 0)
    }
}

/// A job an AI app asks for, priced before it starts.
struct AgentJob {
    enum Kind: String, Codable {
        case render, refPack, pictures, voice, training

        /// Compute saves a row for these, under the job's ID, before anything is sent to RunPod.
        var hasComputeRow: Bool {
            self == .render || self == .refPack || self == .pictures
        }

        /// A rented GPU bills until RunPod confirms that it has stopped, whatever became of the run on it.
        var isRental: Bool {
            self == .training
        }
    }

    /// The ID its take, picture batch or build has in Compute.
    let id: UUID
    let kind: Kind
    let title: String
    let most: MostItCanCost
}

/// A job that failed when Studio can tell what it cost, which is nothing when it was never sent.
struct AgentJobFailure: LocalizedError {
    let cost: Double
    let reason: String
    var errorDescription: String? {
        reason
    }
}

/// What is known of the GPU an AI app's training run rents.
enum AgentRental {
    /// It bills, or RunPod has not said that it stopped.
    case mayBill
    /// Nil when Studio never saw it run, so it counts as the most it could cost.
    case stopped(cost: Double?)
    /// Studio has no record of one. That record comes before the request to RunPod.
    case never
}

/// Comes only from the quotes Studio shows a person, so an AI app's job has no price of its own.
struct MostItCanCost {
    let dollars: Double
    /// How many jobs RunPod is sent. An H3 sequence prepares on one GPU and renders on another.
    let stages: Int

    init(serverless prices: [ServerlessPost.Price]) {
        dollars = prices.reduce(0) { $0 + $1.maximumExecutionCost }
        stages = prices.count
    }

    /// A lab charges for the words of a voice line and for the sound it makes of them.
    init?(voice request: VoiceAuditionRequest) {
        guard let most = request.mostUSD else { return nil }
        dollars = most
        stages = 1
    }

    /// The rental's spending limit must be set to `dollars`. Its stop time can move later, but never past that limit.
    init(rental stop: RentalStopTime) {
        dollars = stop.mostUSD
        stages = 1
    }
}
