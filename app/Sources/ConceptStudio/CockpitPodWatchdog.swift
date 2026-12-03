import ConceptCore
import Foundation

struct CockpitPodProtection: Codable, Equatable, Sendable {
    let spendingLimitUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int
    let startsAt: Date
    var minimumSpentUSD = 0.0

    var startsAtMilliseconds: Int64 {
        Int64((startsAt.timeIntervalSince1970 * 1000).rounded(.down))
    }

    func bootArguments(for template: CockpitPodInventory.Template) throws -> JSONObject {
        guard spendingLimitUSD.isFinite, spendingLimitUSD > 0,
              hourlyRateUSD.isFinite, hourlyRateUSD > 0,
              minimumSpentUSD.isFinite, minimumSpentUSD >= 0,
              (1 ... GPUWorkspace.maxWatchdogIdleMinutes).contains(idleMinutes) else {
            throw StudioError.message("Approve a valid H3 spending limit, hourly rate and idle interval.")
        }
        guard let original = template.protectedBootCommand,
              let resource = Bundle.module.url(
                  forResource: "pod_watchdog", withExtension: "py", subdirectory: "Cockpit"
              ) else {
            throw StudioError.message("The H3 Lab boot command cannot carry the spending and idle guard.")
        }
        let source = try Data(contentsOf: resource).base64EncodedString()
        let policy = JSONValue.object([
            "starts_at_ms": .int(Int(startsAtMilliseconds)),
            "spending_limit_usd": .double(spendingLimitUSD),
            "hourly_rate_usd": .double(hourlyRateUSD),
            "idle_minutes": .int(idleMinutes),
            "minimum_spent_usd": .double(minimumSpentUSD),
        ]).pythonDumps()
        let wrapped = """
        guard_dir=$(mktemp -d) || exit 1
        printf '%s' '\(source)' | base64 -d > "$guard_dir/pod_watchdog.py" || exit 1
        guard_ready="$guard_dir/started"
        python3 -u "$guard_dir/pod_watchdog.py" '\(policy)' "$guard_ready" &
        guard_pid=$!
        for ((attempt=0; attempt<100; attempt++)); do
          [[ -s "$guard_ready" ]] && break
          kill -0 "$guard_pid" 2>/dev/null || exit 1
          sleep 0.1
        done
        [[ -s "$guard_ready" ]] || exit 1
        if [[ "$(<"$guard_ready")" != armed ]]; then
          wait "$guard_pid"
          exit 1
        fi
        \(original)
        """
        return ["entrypoint": .array([.string("/bin/bash"), .string("-lc")]), "cmd": .array([.string(wrapped)])]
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

    private enum CodingKeys: String, CodingKey {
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
            && spentUSD >= protection.minimumSpentUSD && spentUSD < spendingLimitUSD
            && state == "armed" && reason == nil && (-5 ... 20).contains(age)
    }
}
