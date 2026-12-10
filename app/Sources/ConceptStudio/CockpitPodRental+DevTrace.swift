import Foundation

extension CockpitPodRental {
    /// Records what a guard poll saw, once per change of pod status or heartbeat, and passes the heartbeat on.
    func tracePoll(
        _ current: RentedPod, policy: CockpitPodProtection, heartbeat: CockpitPodGuardStatus?, now: Date
    ) -> CockpitPodGuardStatus? {
        guard DevTrace.shared.enabled else { return heartbeat }
        let failing = heartbeat?.unarmedChecks(for: current.id, protection: policy, now: now) ?? []
        let signature = [
            current.status, heartbeat?.state ?? "unread", heartbeat?.reason ?? "-", heartbeat?.activity ?? "-",
            heartbeat?.stopProbe ?? "-", failing.filter { !$0.hasPrefix("heartbeat is") }.joined(separator: ","),
        ].joined(separator: "|")
        guard DevTrace.shared.changed(current.id, signature) else { return heartbeat }
        DevTrace.shared.event("H3 Lab poll", trace: current.id, [
            "pod.status": current.status, "pod.cost": current.cost,
            "seconds_since_start": Int(now.timeIntervalSince(policy.startsAt)),
            "guard.read": heartbeat != nil, "guard.state": heartbeat?.state, "guard.reason": heartbeat?.reason,
            "guard.activity": heartbeat?.activity, "guard.stop_probe": heartbeat?.stopProbe,
            "guard.spent_usd": heartbeat?.spentUSD, "guard.armed": heartbeat?.watchdog?.armed,
            "guard.unarmed_checks": failing.isEmpty ? nil : failing.joined(separator: "; "),
        ])
        return heartbeat
    }

    /// The poll record just before an error stop already names the failing guard checks and stop probe.
    func traceStop(_ current: RentedPod, reason: TelemetryEndReason) {
        DevTrace.shared.event("H3 Lab stop", trace: current.id, level: reason == .error ? .error : .info, [
            "reason": reason.rawValue, "pod.status": current.status, "pod.cost": current.cost,
            "guard.state": lastGuardStatus?.state, "guard.stop_probe": lastGuardStatus?.stopProbe,
        ])
    }
}

extension CockpitPodGuardStatus {
    /// The conditions of `isArmed` that this heartbeat fails, named for developer tracing.
    func unarmedChecks(for podID: String, protection: CockpitPodProtection, now: Date) -> [String] {
        let age = now.timeIntervalSince1970 - Double(observedAtMilliseconds) / 1000
        let keepIdle = (watchdog?.keepRunningWhenIdle ?? false) == (protection.keepsRunningWhenIdle ?? false)
        let spendWindow = spentUSD >= protection.minimumSpentUSD
            && spentUSD < (watchdog?.budgetUSD ?? spendingLimitUSD)
        let checks: [(String, Bool)] = [
            ("pod id \(self.podID) is not \(podID)", self.podID == podID),
            ("start time differs", startsAtMilliseconds == protection.startsAtMilliseconds),
            ("spending limit differs", spendingLimitUSD == protection.spendingLimitUSD),
            ("hourly rate differs", hourlyRateUSD == protection.hourlyRateUSD),
            ("idle minutes differ", idleMinutes == protection.idleMinutes),
            ("keep-running-when-idle differs", keepIdle),
            ("spend \(spentUSD) outside its window", spendWindow),
            ("state is \(state)", state == "armed"),
            ("reason is \(reason ?? "")", reason == nil),
            ("heartbeat is \(Int(age)) s old", (-5 ... 20).contains(age)),
        ]
        return checks.filter { !$0.1 }.map(\.0)
    }
}
