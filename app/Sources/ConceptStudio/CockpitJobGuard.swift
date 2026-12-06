import ConceptCore
import Foundation

extension CockpitPodProtection {
    func approveJob(
        id: UUID, stopAtUSD: Double, podID: String, previousID: String?,
        accountKey: String, transport: any HTTPTransport, clock: @Sendable () -> Date
    ) async throws -> CockpitPodGuardStatus {
        guard podID.range(of: #"^[a-zA-Z0-9]+$"#, options: .regularExpression) != nil,
              stopAtUSD.isFinite, stopAtUSD > minimumSpentUSD, stopAtUSD <= spendingLimitUSD else {
            throw StudioError.message("Approve a job ceiling within the H3 rental's remaining budget.")
        }
        let url = RunPodProvider.proxyURL(podID: podID, port: Self.jobControlPort).appendingPathComponent("watchdog")
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        try request.setValue("Bearer " + jobToken(accountKey: accountKey), forHTTPHeaderField: "Authorization")
        request.httpBody = JSONValue.object([
            "pod_id": .string(podID), "starts_at_ms": .int(Int(startsAtMilliseconds)),
            "run_budget_id": .string(id.uuidString), "run_stop_at_usd": .double(stopAtUSD),
            "expected_run_budget_id": previousID.map(JSONValue.string) ?? .null,
        ]).pythonDumpsData()
        let wire: any HTTPTransport = if let urlTransport = transport as? URLSessionTransport {
            NoRedirectHTTPTransport(session: urlTransport.session, timeout: 15)
        } else {
            transport
        }
        let response = try await wire.send(request)
        guard response.status == 200, response.body.count <= 4096,
              let report = try? JSONDecoder().decode(CockpitPodGuardStatus.self, from: response.body),
              report.isArmed(for: podID, protection: self, now: clock()),
              let guardReport = report.watchdog, guardReport.armed, guardReport.canSelfStopPod,
              guardReport.podID == podID, guardReport.runBudgetID == id.uuidString,
              guardReport.runStopAtUSD == stopAtUSD, guardReport.budgetUSD == stopAtUSD,
              guardReport.rentalBudgetUSD == spendingLimitUSD else {
            throw StudioError
                .message("H3 Lab did not confirm this job's spending limit. Check Compute before retrying.")
        }
        return report
    }
}

extension CockpitPodRental {
    func effectiveSpendingLimit(for podID: String, policy: CockpitPodProtection) -> Double {
        let local = compute?.jobs.records.last {
            $0.kind == .render && $0.podID == podID && ($0.startedAt ?? .distantPast) >= policy.startsAt
        }
        let report = lastGuardStatus
        let remote = report?.podID == podID && report?.startsAtMilliseconds == policy.startsAtMilliseconds
            ? report?.watchdog?.budgetUSD : nil
        return min(policy.spendingLimitUSD, local?.ceiling ?? .infinity, remote ?? .infinity)
    }

    /// A managed Comfy submission needs a fresh acknowledgment for this pod, start and job.
    func acknowledgedJob(id: UUID, stopAtUSD: Double) async throws -> CockpitPodGuardStatus {
        guard let receipt, !receipt.stopped, !stopRequested, let podID = receipt.id,
              Self.validPodID(podID), let policy = receipt.protection, let readyURL,
              readyURL == RunPodProvider.proxyURL(podID: podID, port: CockpitPodInventory.port),
              lastGuardStatus?.isArmed(for: podID, protection: policy, now: clock()) == true else {
            throw StudioError.message("Wait for H3 Lab to confirm its spending and idle protection.")
        }
        let provider = try currentProvider()
        guard SavedPod.fingerprint(provider.key) == receipt.account else {
            throw StudioError.message("Restore the RunPod account that rented this H3 pod.")
        }
        let previousID = lastGuardStatus?.watchdog?.runBudgetID
        let report = try await policy.approveJob(
            id: id, stopAtUSD: stopAtUSD, podID: podID, previousID: previousID,
            accountKey: provider.key, transport: provider.transport, clock: clock
        )
        guard self.receipt?.id == podID, self.receipt?.protection == policy,
              self.receipt?.account == receipt.account, self.readyURL == readyURL, !stopRequested,
              try SavedPod.fingerprint(currentProvider().key) == receipt.account else {
            throw StudioError.message("The H3 pod or account changed during spending approval.")
        }
        return report
    }
}
