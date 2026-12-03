import ConceptCore
@testable import ConceptStudio
import Foundation
import Testing

struct CockpitPodWatchdogTests {
    @Test func shipsGuardAndStartsItBeforeTheUnmodifiedPrivateKitBoot() throws {
        let original = #"curl -fsSL -H "Authorization: Bearer $HF_TOKEN" -o /boot-v2.sh https://huggingface.co/RationallyPrime/h3-pod-kit/resolve/main/kit/boot/boot-v2.sh && exec bash /boot-v2.sh"#
        let template = template(boot: original)
        let boot = try protection().bootArguments(for: template)
        #expect(boot["entrypoint"] == .array([.string("/bin/bash"), .string("-lc")]))
        let arguments = try #require(boot["cmd"]?.arrayValue)
        let command = try #require(arguments.first?.stringValue)
        #expect(arguments.count == 1)
        #expect(command.contains("pod_watchdog.py"))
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
            try protection().bootArguments(for: template(boot: "/unprotected-boot.sh"))
        }
        #expect(throws: StudioError.self) {
            try protection().bootArguments(for: template(boot: original, env: ["RUNPOD_API_KEY": "configured"]))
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

    private func protection(rate: Double = 1.8) -> CockpitPodProtection {
        CockpitPodProtection(
            spendingLimitUSD: 9.5, hourlyRateUSD: rate, idleMinutes: 12,
            startsAt: Date(timeIntervalSince1970: 1000), minimumSpentUSD: 0.5
        )
    }

    private func template(boot: String, env: [String: String]? = nil) -> CockpitPodInventory.Template {
        CockpitPodInventory.Template(
            name: "H3 Lab", ports: ["8188/http"], disk: 500, mounts: nil,
            entrypoint: ["/bin/bash", "-lc"], cmd: [boot], env: env
        )
    }
}
