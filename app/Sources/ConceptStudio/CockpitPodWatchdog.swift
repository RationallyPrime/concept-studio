import ConceptCore
import CryptoKit
import Foundation

struct CockpitPodProtection: Codable, Equatable, Sendable {
    let spendingLimitUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int
    let startsAt: Date
    var minimumSpentUSD = 0.0
    var controlNonce: UUID?
    var keepsRunningWhenIdle: Bool?

    static let jobControlPort = 8801

    func jobToken(accountKey: String) throws -> String {
        guard let controlNonce, !accountKey.isEmpty else {
            throw StudioError.message("Stop and resume H3 Lab with an approved quote to install its job guard.")
        }
        let context = Data("ConceptStudio/H3/job-policy/v1/\(controlNonce.uuidString)".utf8)
        let signature = HMAC<SHA256>.authenticationCode(
            for: context, using: SymmetricKey(data: Data(accountKey.utf8))
        )
        return Data(signature).base64EncodedString()
    }

    var startsAtMilliseconds: Int64 {
        Int64((startsAt.timeIntervalSince1970 * 1000).rounded(.down))
    }

    func bootArguments(for template: CockpitPodInventory.Template, accountKey: String) throws -> JSONObject {
        guard spendingLimitUSD.isFinite, spendingLimitUSD > 0,
              hourlyRateUSD.isFinite, hourlyRateUSD > 0,
              minimumSpentUSD.isFinite, minimumSpentUSD >= 0,
              (1 ... GPUWorkspace.maxWatchdogIdleMinutes).contains(idleMinutes) else {
            throw StudioError.message("Approve a valid H3 spending limit, hourly rate and idle interval.")
        }
        guard let original = template.protectedBootCommand,
              let resource = Bundle.module.url(
                  forResource: "pod_watchdog", withExtension: "py", subdirectory: "Cockpit"
              ),
              let evaluator = Bundle.module.url(forResource: "compute_policy", withExtension: "py") else {
            throw StudioError.message("The H3 Lab boot command cannot carry the spending and idle guard.")
        }
        let source = try Data(contentsOf: resource).base64EncodedString()
        let evaluatorSource = try Data(contentsOf: evaluator).base64EncodedString()
        let token = try jobToken(accountKey: accountKey)
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let policy = JSONValue.object([
            "control_digest": .string(digest),
            "control_port": .int(Self.jobControlPort),
            "keep_running_when_idle": .bool(keepsRunningWhenIdle ?? false),
            "starts_at_ms": .int(Int(startsAtMilliseconds)),
            "spending_limit_usd": .double(spendingLimitUSD),
            "hourly_rate_usd": .double(hourlyRateUSD),
            "idle_minutes": .int(idleMinutes),
            "minimum_spent_usd": .double(minimumSpentUSD),
        ]).pythonDumps()
        let escapedBoot = original.replacingOccurrences(of: "'", with: "'\"'\"'")
        let wrapped = """
        export HF_TOKEN="${HF_TOKEN:-${\(Self.hubTokenFallback):-}}"
        guard_dir=$(mktemp -d) || exit 1
        printf '%s' '\(source)' | base64 -d > "$guard_dir/pod_watchdog.py" || exit 1
        printf '%s' '\(evaluatorSource)' | base64 -d > "$guard_dir/compute_policy.py" || exit 1
        exec python3 -u "$guard_dir/pod_watchdog.py" '\(policy)' '\(escapedBoot)'
        """
        let guardPort = "\(Self.jobControlPort)/http"
        let ports = template.ports.contains(guardPort) ? template.ports : template.ports + [guardPort]
        var arguments: JSONObject = [
            "entrypoint": .array([.string("/bin/bash"), .string("-lc")]), "cmd": .array([.string(wrapped)]),
            "ports": .array(ports.map(JSONValue.string)),
        ]
        if let env = Self.podEnvironment(template.env) { arguments["env"] = env }
        return arguments
    }

    /// The boot command fetches the private H3 kit with `$HF_TOKEN`. A pod created from the template through the
    /// API did not receive the template's `HF_TOKEN` (2026-12-11: every other secret arrived), so the boot failed
    /// with 401 and the guard stopped the pod. The template's environment, RunPod secret references only, goes in
    /// the request itself, and the Hub token also travels under a second name the boot wrapper falls back to.
    static let hubTokenFallback = "CONCEPTSTUDIO_HF_TOKEN"

    static func podEnvironment(_ template: [String: String]?) -> JSONValue? {
        guard var env = template, !env.isEmpty else { return nil }
        if let hub = env["HF_TOKEN"] { env[hubTokenFallback] = hub }
        return .object(JSONObject(env.sorted { $0.key < $1.key }.map { ($0.key, JSONValue.string($0.value)) }))
    }
}

struct CockpitPodGuardStatus: Decodable, Equatable, Sendable {
    let podID: String
    let startsAtMilliseconds: Int64
    let observedAtMilliseconds: Int64
    let state: String
    let reason: String?
    let spentUSD: Double
    let spendingLimitUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int

    var watchdog: PodWatchdogStatus?
    var activity: String?
    var runningPromptID: String?
    var pendingPromptID: String?
    var completedPromptID: String?
    /// Why the pod guard has (or has not) found its stop command; read only by developer tracing.
    var stopProbe: String?

    private enum CodingKeys: String, CodingKey {
        case watchdog, activity
        case stopProbe = "stop_probe"
        case runningPromptID = "running_prompt_id"
        case pendingPromptID = "pending_prompt_id"
        case completedPromptID = "completed_prompt_id"
        case podID = "pod_id"
        case startsAtMilliseconds = "starts_at_ms"
        case observedAtMilliseconds = "observed_at_ms"
        case state, reason
        case spentUSD = "spent_usd"
        case spendingLimitUSD = "spending_limit_usd"
        case hourlyRateUSD = "hourly_rate_usd"
        case idleMinutes = "idle_minutes"
    }

    func isArmed(for podID: String, protection: CockpitPodProtection, now: Date = Date()) -> Bool {
        let age = now.timeIntervalSince1970 - Double(observedAtMilliseconds) / 1000
        return self.podID == podID
            && startsAtMilliseconds == protection.startsAtMilliseconds
            && spendingLimitUSD == protection.spendingLimitUSD
            && hourlyRateUSD == protection.hourlyRateUSD
            && idleMinutes == protection.idleMinutes
            && (watchdog?.keepRunningWhenIdle ?? false) == (protection.keepsRunningWhenIdle ?? false)
            && spentUSD >= protection.minimumSpentUSD && spentUSD < (watchdog?.budgetUSD ?? spendingLimitUSD)
            && state == "armed" && reason == nil && (-5 ... 20).contains(age)
    }
}
