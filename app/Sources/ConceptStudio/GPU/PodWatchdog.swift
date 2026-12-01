import ConceptCore
import Foundation

struct AgentHealth: Decodable, Equatable, Sendable {
    let watchdog: Bool
    let watchdogPodKey: Bool
    let renewableOutputHold: Bool
    let scopedBudgets: Bool

    enum CodingKeys: String, CodingKey {
        case watchdog
        case watchdogPodKey = "watchdog_pod_key"
        case renewableOutputHold = "watchdog_renewable_output_hold"
        case scopedBudgets = "watchdog_scoped_budgets"
    }

    init(
        watchdog: Bool = false,
        watchdogPodKey: Bool = false,
        renewableOutputHold: Bool = false,
        scopedBudgets: Bool = false
    ) {
        self.watchdog = watchdog
        self.watchdogPodKey = watchdogPodKey
        self.renewableOutputHold = renewableOutputHold
        self.scopedBudgets = scopedBudgets
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        watchdog = try values.decodeIfPresent(Bool.self, forKey: .watchdog) ?? false
        watchdogPodKey = try values.decodeIfPresent(Bool.self, forKey: .watchdogPodKey) ?? false
        renewableOutputHold = try values.decodeIfPresent(Bool.self, forKey: .renewableOutputHold) ?? false
        scopedBudgets = try values.decodeIfPresent(Bool.self, forKey: .scopedBudgets) ?? false
    }
}

struct PodWatchdogRequest: Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    let enabled: Bool
    var budgetUSD: Double?
    var runStopAtUSD: Double?
    var runBudgetID: String?
    var runClaim: WatchdogRunClaim?
    var preservesRunCeiling = false
    var allowRentalBudgetIncrease = false
    var spentBeforeArmUSD: Double?
    var hourlyRateUSD: Double?
    var idleMinutes: Int?
    var keepRunningWhenIdle: Bool?
    var outputsUnsettled: Bool?
    var renewOutputHold: Bool?
    var podID: String?
    var runpodAPIKey: String?
    var resetIdle: Bool?

    var description: String {
        "PodWatchdogRequest(enabled: \(enabled), budgetUSD: \(String(describing: budgetUSD)), "
            + "podID: \(String(describing: podID)), hasRunPodAPIKey: \(runpodAPIKey != nil))"
    }

    var debugDescription: String {
        description
    }

    func jsonObject() -> JSONObject {
        var body: JSONObject = ["enabled": .bool(enabled)]
        guard enabled else { return body }
        if let budgetUSD { body["budget_usd"] = .double(budgetUSD) }
        if !preservesRunCeiling { body["run_stop_at_usd"] = runStopAtUSD.map(JSONValue.double) ?? .null }
        if let runBudgetID { body["run_budget_id"] = .string(runBudgetID) }
        if let runClaim { body["expected_run_budget_id"] = runClaim.previousRunID.map(JSONValue.string) ?? .null }
        body["allow_rental_budget_increase"] = .bool(allowRentalBudgetIncrease)
        if let spentBeforeArmUSD { body["spent_before_arm_usd"] = .double(spentBeforeArmUSD) }
        if let hourlyRateUSD { body["hourly_rate_usd"] = .double(hourlyRateUSD) }
        if let idleMinutes { body["idle_minutes"] = .int(idleMinutes) }
        if let keepRunningWhenIdle { body["keep_running_when_idle"] = .bool(keepRunningWhenIdle) }
        if let outputsUnsettled { body["outputs_unsettled"] = .bool(outputsUnsettled) }
        if let renewOutputHold { body["renew_output_hold"] = .bool(renewOutputHold) }
        if let podID, !podID.isEmpty { body["pod_id"] = .string(podID) }
        if let runpodAPIKey, !runpodAPIKey.isEmpty { body["runpod_api_key"] = .string(runpodAPIKey) }
        if let resetIdle { body["reset_idle"] = .bool(resetIdle) }
        return body
    }
}

struct PodWatchdogStatus: Decodable, Equatable, Sendable {
    private(set) var armed: Bool = false
    private(set) var state: String = "disarmed"
    private(set) var budgetUSD: Double?
    private(set) var rentalBudgetUSD: Double?
    private(set) var runStopAtUSD: Double?
    private(set) var runBudgetID: String?
    private(set) var spentBeforeArmUSD: Double?
    private(set) var hourlyRateUSD: Double?
    private(set) var estimatedSpentUSD: Double = 0
    private(set) var remainingUSD: Double?
    private(set) var idleSeconds: Double = 0
    private(set) var idleMinutes: Int?
    private(set) var keepRunningWhenIdle: Bool = false
    private(set) var outputsUnsettled: Bool = false
    private(set) var renewOutputHold: Bool = false
    private(set) var podID: String?
    private(set) var canSelfStopPod: Bool = false
    private(set) var stopConfirmed: Bool = false
    private(set) var stopCredentialSource: String = "none"
    private(set) var triggeredReason: String?
    private(set) var triggeredAt: Date?
    private(set) var stopAttemptError: String?

    static let disarmed = PodWatchdogStatus()

    var isStoppingOrTriggered: Bool {
        state == "stopping" || state == "triggered"
    }
}

extension PodWatchdogStatus {
    enum CodingKeys: String, CodingKey {
        case armed, state
        case budgetUSD = "budget_usd"
        case rentalBudgetUSD = "rental_budget_usd"
        case runStopAtUSD = "run_stop_at_usd"
        case runBudgetID = "run_budget_id"
        case spentBeforeArmUSD = "spent_before_arm_usd"
        case hourlyRateUSD = "hourly_rate_usd"
        case estimatedSpentUSD = "estimated_spent_usd"
        case remainingUSD = "remaining_usd"
        case idleSeconds = "idle_seconds"
        case idleMinutes = "idle_minutes"
        case keepRunningWhenIdle = "keep_running_when_idle"
        case outputsUnsettled = "outputs_unsettled"
        case renewOutputHold = "renew_output_hold"
        case podID = "pod_id"
        case canSelfStopPod = "can_self_stop_pod"
        case stopConfirmed = "stop_confirmed"
        case stopCredentialSource = "stop_credential_source"
        case triggeredReason = "triggered_reason"
        case triggeredAt = "triggered_at"
        case stopAttemptError = "stop_attempt_error"
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        armed = try values.decode(Bool.self, forKey: .armed)
        state = try values.decode(String.self, forKey: .state)
        budgetUSD = try values.decodeIfPresent(Double.self, forKey: .budgetUSD)
        rentalBudgetUSD = try values.decodeIfPresent(Double.self, forKey: .rentalBudgetUSD)
        runStopAtUSD = try values.decodeIfPresent(Double.self, forKey: .runStopAtUSD)
        runBudgetID = try values.decodeIfPresent(String.self, forKey: .runBudgetID)
        spentBeforeArmUSD = try values.decodeIfPresent(Double.self, forKey: .spentBeforeArmUSD)
        hourlyRateUSD = try values.decodeIfPresent(Double.self, forKey: .hourlyRateUSD)
        estimatedSpentUSD = try values.decodeIfPresent(Double.self, forKey: .estimatedSpentUSD) ?? 0
        remainingUSD = try values.decodeIfPresent(Double.self, forKey: .remainingUSD)
        idleSeconds = try values.decodeIfPresent(Double.self, forKey: .idleSeconds) ?? 0
        idleMinutes = try values.decodeIfPresent(Int.self, forKey: .idleMinutes)
        keepRunningWhenIdle = try values.decodeIfPresent(Bool.self, forKey: .keepRunningWhenIdle) ?? false
        outputsUnsettled = try values.decodeIfPresent(Bool.self, forKey: .outputsUnsettled) ?? false
        renewOutputHold = try values.decodeIfPresent(Bool.self, forKey: .renewOutputHold) ?? false
        podID = try values.decodeIfPresent(String.self, forKey: .podID)
        canSelfStopPod = try values.decodeIfPresent(Bool.self, forKey: .canSelfStopPod) ?? false
        stopConfirmed = try values.decodeIfPresent(Bool.self, forKey: .stopConfirmed) ?? false
        stopCredentialSource = try values.decodeIfPresent(String.self, forKey: .stopCredentialSource) ?? "none"
        triggeredReason = try values.decodeIfPresent(String.self, forKey: .triggeredReason)
        let stamp = try values.decodeIfPresent(String.self, forKey: .triggeredAt)
        triggeredAt = stamp.flatMap { try? Date($0, strategy: .iso8601) }
        stopAttemptError = try values.decodeIfPresent(String.self, forKey: .stopAttemptError)
    }
}

struct PodWatchdogTrigger: Codable, Equatable, Sendable {
    enum Stage: String, Codable, Equatable, Sendable {
        case stopping
        case triggeredRetrying
        case triggeredLocalOnly
        case stopRequestedByPod
        case providerConfirmedStopped
    }

    let reason: String
    let triggeredAt: Date?
    let stage: Stage
    let stopAttemptError: String?

    init(reason: String, triggeredAt: Date?, stage: Stage, stopAttemptError: String? = nil) {
        self.reason = reason
        self.triggeredAt = triggeredAt
        self.stage = stage
        self.stopAttemptError = stopAttemptError
    }

    enum CodingKeys: String, CodingKey {
        case reason, triggeredAt, stage, stopAttemptError, podStoppedItself
    }

    init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        reason = try values.decode(String.self, forKey: .reason)
        triggeredAt = try values.decodeIfPresent(Date.self, forKey: .triggeredAt)
        stopAttemptError = try values.decodeIfPresent(String.self, forKey: .stopAttemptError)
        if let decoded = try values.decodeIfPresent(Stage.self, forKey: .stage) {
            stage = decoded
        } else {
            let legacyStopped = try values.decodeIfPresent(Bool.self, forKey: .podStoppedItself) ?? false
            stage = legacyStopped ? .stopRequestedByPod : .triggeredLocalOnly
        }
    }

    func encode(to encoder: any Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(reason, forKey: .reason)
        try values.encodeIfPresent(triggeredAt, forKey: .triggeredAt)
        try values.encode(stage, forKey: .stage)
        try values.encodeIfPresent(stopAttemptError, forKey: .stopAttemptError)
    }

    var summary: String {
        let cause = switch reason {
        case "budget_cap_reached": "it reached its spending limit"
        case "idle_timeout_reached": "it sat idle past your idle limit"
        default: "its watchdog triggered (\(reason))"
        }
        switch stage {
        case .providerConfirmedStopped:
            return "The cloud GPU watchdog stopped this cloud GPU because \(cause)."
        case .stopRequestedByPod:
            return "The cloud GPU watchdog triggered because \(cause) and RunPod accepted its stop request; "
                + "waiting for RunPod to confirm it is stopped."
        case .stopping:
            return "The cloud GPU watchdog triggered because \(cause) and is shutting down local services "
                + "before requesting a RunPod stop."
        case .triggeredRetrying:
            if let stopAttemptError, !stopAttemptError.isEmpty {
                return "The cloud GPU watchdog triggered because \(cause) and stopped local services, "
                    + "but RunPod has not confirmed the pod stop yet (\(stopAttemptError)). Retrying."
            }
            return "The cloud GPU watchdog triggered because \(cause) and stopped local services; "
                + "retrying the RunPod pod stop until confirmed."
        case .triggeredLocalOnly:
            return "The cloud GPU watchdog stopped local GPU services because \(cause). "
                + "This cloud GPU is still running until ConceptStudio or RunPod confirms it is stopped."
        }
    }
}

struct PodWatchdogStoppingError: Error, Sendable {}
struct PodWatchdogPodIDMismatchError: Error, Sendable {}

struct PodWatchdogPolicy: Equatable, Sendable {
    var rentalBudgetUSD: Double
    let runStopAtUSD: Double?
    let runBudgetID: String?
    let preservesRunCeiling: Bool
    let minimumSpentUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int
    let keepRunningWhenIdle: Bool
    let outputsUnsettled: Bool
    let renewOutputHold: Bool
    let podID: String

    var budgetUSD: Double {
        min(rentalBudgetUSD, runStopAtUSD ?? rentalBudgetUSD)
    }

    func matchesRunReceipt(_ status: PodWatchdogStatus) -> Bool {
        status.runStopAtUSD == runStopAtUSD
            && (preservesRunCeiling || status.runBudgetID == (runStopAtUSD == nil ? nil : runBudgetID))
    }
}

enum WatchdogBudgetChange: Equatable {
    case unchanged
    case runRaised
    case rentalRaised(to: Double)
    case runAdmitted(WatchdogRunClaim)
}

struct WatchdogRunClaim: Equatable, Sendable {
    let runID: String
    let previousRunID: String?
}

enum PodWatchdogProtection: Equatable, Sendable {
    case demoSimulated
    case cloudProtected
    case communityCloudMacEnforced
    case unverifiedImageMacEnforced
    case unknownCloudMacEnforced
    case policySyncPending
    case olderImageMacEnforced
    case armingFailed
    case connecting

    var isCloudProtected: Bool {
        self == .cloudProtected
    }

    var symbol: String {
        switch self {
        case .cloudProtected: "checkmark.shield"
        case .demoSimulated: "leaf"
        default: "laptopcomputer"
        }
    }

    var summary: String {
        switch self {
        case .demoSimulated:
            "Demo mode simulates spending limits and idle stops locally. No cloud GPU or credentials are used."
        case .cloudProtected:
            "Protected on the cloud GPU — your spending limit and selected idle settings apply even if this Mac sleeps."
        case .communityCloudMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Community Cloud runs on independent hosts, so ConceptStudio never sends your RunPod API key "
                + "to it; the cloud GPU still stops local training services on its own."
        case .unverifiedImageMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "ConceptStudio could not verify this cloud GPU is running an official ConceptStudio image, "
                + "so your RunPod API key was not sent to it."
        case .unknownCloudMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "ConceptStudio could not verify this cloud GPU is on Secure Cloud under your active RunPod key, "
                + "so your RunPod API key was not sent to it."
        case .policySyncPending:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Waiting for the cloud GPU watchdog to confirm your current spending and idle limits."
        case .olderImageMacEnforced:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Update to a newer pod image for cloud-side protection while this Mac sleeps."
        case .armingFailed:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Cloud-side watchdog could not be armed yet; ConceptStudio will retry automatically."
        case .connecting:
            "Enforced from this Mac while ConceptStudio stays open; closing your lid can suspend checks. "
                + "Cloud-side protection arms once the control agent connects."
        }
    }
}
