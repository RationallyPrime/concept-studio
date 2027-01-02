import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

struct CockpitPodWatchdogTests {
    @Test func bundledComputePolicyIsARegularFileMatchingThePodAgent() throws {
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let canonical = try Data(contentsOf: repo.appendingPathComponent("pod/agent/src/podagent/compute_policy.py"))
        let bundled = try #require(Bundle.module.url(forResource: "compute_policy", withExtension: "py"))
        for url in [repo.appendingPathComponent("app/Sources/ConceptStudio/Resources/compute_policy.py"), bundled] {
            #expect(try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true)
            #expect(try Data(contentsOf: url) == canonical)
        }
    }

    @Test func shipsGuardAndStartsItBeforeTheUnmodifiedPrivateKitBoot() throws {
        let original = #"curl -fsSL -H "Authorization: Bearer $HF_TOKEN" -o /boot-v2.sh https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh && exec bash /boot-v2.sh"#
        let template = template(boot: original)
        let policy = protection()
        let boot = try policy.bootArguments(for: template, accountKey: "fixture-account-key")
        #expect(boot["entrypoint"] == .array([.string("/bin/bash"), .string("-lc")]))
        let arguments = try #require(boot["cmd"]?.arrayValue)
        let command = try #require(arguments.first?.stringValue)
        #expect(arguments.count == 1)
        #expect(command.contains("pod_watchdog.py"))
        #expect(command.contains("compute_policy.py"))
        #expect(!command.contains("fixture-account-key"))
        let bearer = try policy.jobToken(accountKey: "fixture-account-key")
        #expect(!command.contains(bearer))
        #expect(command.contains(#""minimum_spent_usd": 0.5"#))
        #expect(command.contains("exec python3 -u"))
        #expect(command.hasSuffix("'\(original)'"))
        #expect(boot["env"] == nil)

        let bash = Process()
        bash.executableURL = URL(fileURLWithPath: "/bin/bash")
        bash.arguments = ["-n", "-c", command]
        try bash.run()
        bash.waitUntilExit()
        #expect(bash.terminationStatus == 0)
    }

    @Test func refusesTemplateWithoutItsKnownBootOrWithAnOverriddenAccountKey() throws {
        let original = "https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh"
        #expect(throws: StudioError.self) {
            try protection().bootArguments(for: template(boot: "/unprotected-boot.sh"), accountKey: "fixture")
        }
        #expect(throws: StudioError.self) {
            try protection().bootArguments(
                for: template(boot: original, env: ["RUNPOD_API_KEY": "configured"]),
                accountKey: "fixture"
            )
        }
    }

    @Test func requiresFreshMatchingPolicyAndProviderPodForArmedConfirmation() throws {
        let expected = protection()
        let json = """
        {"pod_id":"target123","starts_at_ms":1000000,"observed_at_ms":1010000,"state":"armed",
         "spent_usd":0.64,"spending_limit_usd":9.5,"hourly_rate_usd":1.8,"idle_minutes":12}
        """
        let status = try JSONDecoder().decode(CockpitPodGuardStatus.self, from: Data(json.utf8))
        let current = Date(timeIntervalSince1970: 1015)
        #expect(status.isArmed(for: "target123", protection: expected, now: current))
        #expect(!status.isArmed(for: "different123", protection: expected, now: current))
        #expect(!status.isArmed(for: "target123", protection: protection(rate: 1.9), now: current))
        #expect(!status.isArmed(
            for: "target123", protection: expected, now: Date(timeIntervalSince1970: 1040)
        ))
    }

    @Test(arguments: ["approved", "stale", "wrong pod", "wrong job", "expired", "redirect"])
    func jobRequiresExactAuthenticatedAcknowledgment(mode: String) async throws {
        let expected = protection()
        let id = UUID()
        let key = "test-account-key"
        let token = try expected.jobToken(accountKey: key)
        let podID = mode == "wrong pod" ? "different" : "pod123"
        let replyID = mode == "wrong job" ? UUID() : id
        let observed = mode == "stale" ? 910_000 : 1_009_000
        let spend = mode == "expired" ? 1.0 : 0.7
        let body = """
        {"pod_id":"\(podID)","starts_at_ms":1000000,"observed_at_ms":\(observed),"state":"armed",
         "spent_usd":\(spend),"spending_limit_usd":9.5,"hourly_rate_usd":1.8,"idle_minutes":12,
         "watchdog":{"pod_id":"\(podID)","armed":true,"can_self_stop_pod":true,"state":"armed",
                     "run_budget_id":"\(replyID.uuidString)","run_stop_at_usd":1,
                     "budget_usd":1,"rental_budget_usd":9.5}}
        """
        let wire = GuardWire(token: token, body: Data(body.utf8), status: mode == "redirect" ? 307 : 200)
        func request() async throws -> CockpitPodGuardStatus {
            try await expected.approveJob(
                id: id, stopAtUSD: 1, podID: "pod123", previousID: nil, accountKey: key,
                transport: wire, clock: { Date(timeIntervalSince1970: 1010) }
            )
        }
        if mode == "approved" {
            let status = try await request()
            #expect(status.watchdog?.runBudgetID == id.uuidString)
        } else {
            await #expect(throws: StudioError.self) { try await request() }
        }
    }

    @Test func ltxBootOptsIntoExactlyThePinnedGraphInventoryUnderTheSpendingGuard() throws {
        let boot = #"curl -fsSL https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh"#
        var policy = protection()
        policy.includeLTX = true
        #expect(throws: StudioError.self) { try policy.bootArguments(for: template(boot: boot), accountKey: "fixture") }
        let pod = template(boot: boot, env: [CockpitPodProtection.hubTokenFallback: "fixture-read-token"])
        let payload = try policy.bootArguments(for: pod, accountKey: "fixture-account-key")
        let command = try #require(payload["cmd"]?.arrayValue?.first?.stringValue)
        #expect(!command.contains("fixture-read-token"))
        #expect(!command.contains("fixture-account-key"))
        #expect(payload["env"] == nil)
        let guardStart = try #require(command.range(of: "exec python3 -u")?.lowerBound)
        let download = try #require(command.range(of: "RENDER_WEIGHT_GROUPS=ltx")?.lowerBound)
        #expect(guardStart < download)
        let manifest = try #require(Bundle.module.url(forResource: "weights", withExtension: "txt"))
        let rows = try String(contentsOf: manifest, encoding: .utf8).split(separator: "\n")
            .filter { $0.hasPrefix("ltx|") }
        let revision = try #require(ModelTable.shared.row(id: "ltx-2.5")?.source.revision)
        let graph = try LTXClip.graph(
            id: UUID(), prompt: "A cube moves.", seed: 1, frames: 121,
            canvas: .init(width: 768, height: 512), inputs: []
        )
        #expect(rows.count == 5)
        for row in rows {
            let parts = row.split(separator: "|")
            try #require(parts.count == 4)
            #expect(parts[2].count == 64)
            #expect(parts[3] == "Lightricks/LTX-2.5/resolve/\(revision)/\(parts[1])")
            let filename = try #require(parts[1].split(separator: "/").last)
            #expect(JSONValue.object(graph).pythonDumps().contains(String(filename)))
        }
        for script in try [command, CockpitPodProtection.ltxBoot(template: pod)] {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/bash")
            check.arguments = ["-n", "-c", script]
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0)
        }
    }

    private func protection(rate: Double = 1.8) -> CockpitPodProtection {
        CockpitPodProtection(
            spendingLimitUSD: 9.5, hourlyRateUSD: rate, idleMinutes: 12,
            startsAt: Date(timeIntervalSince1970: 1000), minimumSpentUSD: 0.5, controlNonce: UUID()
        )
    }

    private func template(boot: String, env: [String: String]? = nil) -> CockpitPodInventory.Template {
        CockpitPodInventory.Template(
            name: "H3 Lab", ports: ["8188/http"], disk: 500, mounts: nil,
            entrypoint: ["/bin/bash", "-lc"], cmd: [boot], env: env, image: nil
        )
    }
}

private struct GuardWire: HTTPTransport {
    let token: String
    let body: Data
    let status: Int

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        #expect(request.url?.absoluteString == "https://pod123-8801.proxy.runpod.net/watchdog")
        #expect(request.httpMethod == "PUT")
        #expect(request.value(forHTTPHeaderField: "Authorization") == "Bearer " + token)
        let body = try JSONValue(parsing: #require(request.httpBody)).objectValue
        #expect(body?["expected_run_budget_id"] == .null)
        #expect(body?["starts_at_ms"] == .int(1_000_000))
        return HTTPResponse(status: status, body: self.body)
    }
}
