import ConceptCore
import CryptoKit
import Foundation

/// Which model weight groups a managed render pod boots.
enum CockpitRentalProfile: String, Codable, CaseIterable, Equatable, Sendable {
    case h3Only = "h3"
    case h3AndLTX = "h3+ltx"
    case ltxOnly = "ltx"

    var title: String {
        switch self {
        case .h3Only: "H3"
        case .h3AndLTX: "H3 + LTX-2.5"
        case .ltxOnly: "LTX-2.5 only"
        }
    }

    var podTitle: String {
        self == .ltxOnly ? "LTX-2.5 Render" : "H3 Lab"
    }

    var includesH3: Bool {
        self != .ltxOnly
    }

    var includesLTX: Bool {
        self != .h3Only
    }

    var usesGuardedRenderImage: Bool {
        self == .ltxOnly
    }
}

struct CockpitPodProtection: Codable, Equatable, Sendable {
    let spendingLimitUSD: Double
    let hourlyRateUSD: Double
    let idleMinutes: Int
    let startsAt: Date
    var minimumSpentUSD = 0.0
    var controlNonce: UUID?
    var keepsRunningWhenIdle: Bool?
    var includeLTX: Bool?
    var profile: CockpitRentalProfile?

    var resolvedProfile: CockpitRentalProfile {
        if let profile { return profile }
        return includeLTX == true ? .h3AndLTX : .h3Only
    }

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

    func bootArguments(
        for template: CockpitPodInventory.Template,
        accountKey: String,
        expectedImage: String? = nil,
        temporaryOutputs: Bool = false
    ) throws -> JSONObject {
        guard spendingLimitUSD.isFinite, spendingLimitUSD > 0,
              hourlyRateUSD.isFinite, hourlyRateUSD > 0,
              minimumSpentUSD.isFinite, minimumSpentUSD >= 0,
              (1 ... GPUWorkspace.maxWatchdogIdleMinutes).contains(idleMinutes) else {
            throw StudioError.message("Approve a valid spending limit, hourly rate and idle interval.")
        }
        guard let resource = Bundle.module.url(
                  forResource: "pod_watchdog", withExtension: "py", subdirectory: "Cockpit"
              ),
              let evaluator = Bundle.module.url(forResource: "compute_policy", withExtension: "py") else {
            throw StudioError.message("The render boot command cannot carry the spending and idle guard.")
        }
        let boot: String
        switch resolvedProfile {
        case .h3Only:
            guard let original = template.protectedBootCommand else {
                throw StudioError.message("The H3 Lab boot command cannot carry the spending and idle guard.")
            }
            boot = original
        case .h3AndLTX:
            boot = try Self.ltxBoot(template: template)
        case .ltxOnly:
            boot = try Self.ltxOnlyBoot(template: template, expectedImage: expectedImage)
        }
        let source = try Data(contentsOf: resource).base64EncodedString()
        let evaluatorSource = try Data(contentsOf: evaluator).base64EncodedString()
        let token = try jobToken(accountKey: accountKey)
        let digest = SHA256.hash(data: Data(token.utf8)).map { String(format: "%02x", $0) }.joined()
        let policy = JSONValue.object([
            "temporary_outputs": .bool(temporaryOutputs),
            "kit_output": .bool(resolvedProfile.includesH3),
            "control_digest": .string(digest),
            "control_port": .int(Self.jobControlPort),
            "keep_running_when_idle": .bool(keepsRunningWhenIdle ?? false),
            "starts_at_ms": .int(Int(startsAtMilliseconds)),
            "spending_limit_usd": .double(spendingLimitUSD),
            "hourly_rate_usd": .double(hourlyRateUSD),
            "idle_minutes": .int(idleMinutes),
            "minimum_spent_usd": .double(minimumSpentUSD),
        ]).pythonDumps()
        let escapedBoot = boot.replacingOccurrences(of: "'", with: "'\"'\"'")
        let wrapped = """
        export HF_TOKEN="${HF_TOKEN:-${\(Self.hubTokenFallback):-}}"
        guard_dir=$(mktemp -d) || exit 1
        printf '%s' '\(source)' | base64 -d > "$guard_dir/pod_watchdog.py" || exit 1
        printf '%s' '\(evaluatorSource)' | base64 -d > "$guard_dir/compute_policy.py" || exit 1
        exec python3 -u "$guard_dir/pod_watchdog.py" '\(policy)' '\(escapedBoot)'
        """
        let guardPort = "\(Self.jobControlPort)/http"
        let ports = template.ports.contains(guardPort) ? template.ports : template.ports + [guardPort]
        return [
            "entrypoint": .array([.string("/bin/bash"), .string("-lc")]), "cmd": .array([.string(wrapped)]),
            "ports": .array(ports.map(JSONValue.string)),
        ]
    }

    /// Single source of truth for the LTX-2.5 Hub repository address so a future approved mirror changes in one place.
    static var ltxWeightRepository: String {
        ModelTable.shared.row(id: "ltx-2.5")?.modelRef ?? "Lightricks/LTX-2.5"
    }

    /// Verified 5-row LTX-2.5 weight inventory and SHA-256 downloader shared by mixed and LTX-only boots.
    static func ltxInventoryPayload() throws -> (rows: [String], filesBase64: String, scriptBase64: String) {
        guard let source = Bundle.module.url(forResource: "weights", withExtension: "txt"),
              let downloader = Bundle.module.url(forResource: "fetch-weights", withExtension: "sh") else {
            throw StudioError.message("The LTX-2.5 weight inventory is missing from the app.")
        }
        let rows = try String(contentsOf: source, encoding: .utf8).split(separator: "\n")
            .map(String.init)
            .filter { $0.hasPrefix("ltx|") }
        guard rows.count == 5 else { throw StudioError.message("The LTX-2.5 weight inventory is incomplete.") }
        let sourcePrefix = "\(ltxWeightRepository)/resolve/"
        for row in rows {
            let parts = row.split(separator: "|")
            guard parts.count == 4, parts[0] == "ltx", parts[2].count == 64,
                  parts[2].allSatisfy(\.isHexDigit),
                  parts[3].hasPrefix(sourcePrefix) else {
                throw StudioError.message("The LTX-2.5 weight inventory contains an invalid entry.")
            }
        }
        let files = Data((rows.joined(separator: "\n") + "\n").utf8).base64EncodedString()
        let script = try Data(contentsOf: downloader).base64EncodedString()
        return (rows, files, script)
    }

    /// Checks only that the RunPod template declares `CONCEPTSTUDIO_HF_TOKEN`; remote Hugging Face
    /// gate approval for `Lightricks/LTX-2.5` is not verified until the pod downloads the weights.
    private static func requireLTXHubSecret(on template: CockpitPodInventory.Template) throws {
        guard template.env?[hubTokenFallback]?.isEmpty == false else {
            throw StudioError.message("Set the Hugging Face read secret \(hubTokenFallback) "
                + "on the RunPod template. Use an account with LTX-2.5 access.")
        }
    }

    /// Run *inside* the protected workload for an isolated LTX-2.5-only rental on the guarded
    /// `concept-studio-render` image. Unpacks the verified 5-row `ltx` inventory and launches ComfyUI
    /// through `/opt/render/start-comfy.sh` with `RENDER_WEIGHT_GROUPS=ltx` so there is one launch path
    /// and H3 weights and runtime packs are skipped.
    static func ltxOnlyBoot(
        template: CockpitPodInventory.Template,
        expectedImage: String?
    ) throws -> String {
        guard let expectedImage, template.isGuardedRenderTemplate(expectedImage: expectedImage) else {
            throw StudioError.message(
                "LTX-2.5-only rentals require the approved concept-studio-render template pinned by immutable "
                    + "image digest. The H3 Lab boot-v2 template cannot isolate LTX-2.5 without H3 downloads."
            )
        }
        try requireLTXHubSecret(on: template)
        let inventory = try ltxInventoryPayload()
        return """
        set -eo pipefail
        test -n "$HF_TOKEN" || exit 1
        ltx_dir=$(mktemp -d) || exit 1
        printf %s \(inventory.filesBase64) | base64 -d > "$ltx_dir/weights.txt"
        printf %s \(inventory.scriptBase64) | base64 -d > "$ltx_dir/fetch.sh"
        chmod +x "$ltx_dir/fetch.sh"
        export RENDER_WEIGHT_GROUPS=ltx
        export RENDER_OUTPUT_DIRECTORY="${RENDER_OUTPUT_DIRECTORY:-/outputs/output}"
        export RENDER_WEIGHTS_MANIFEST="$ltx_dir/weights.txt"
        export RENDER_FETCH_WEIGHTS="$ltx_dir/fetch.sh"
        exec "${RENDER_START_COMFY:-/opt/render/start-comfy.sh}"
        """
    }

    /// Run *inside* the protected workload for a mixed H3 + LTX rental on the H3 kit template.
    /// The kit replaces its Comfy installation during startup, so link verified files only after its
    /// environment handoff. Kit library sync ignores symlinks. Gated weights must not be copied into
    /// a shared model library.
    static func ltxBoot(template: CockpitPodInventory.Template) throws -> String {
        guard let original = template.protectedBootCommand else {
            throw StudioError.message("Choose a guarded render template before adding LTX-2.5 weights.")
        }
        try requireLTXHubSecret(on: template)
        let inventory = try ltxInventoryPayload()
        return """
        set -eo pipefail
        test -n "$HF_TOKEN" || exit 1
        root=/workspace/conceptstudio-ltx
        mkdir -p "$root"
        printf %s \(inventory.filesBase64) | base64 -d > "$root/weights.txt"
        printf %s \(inventory.scriptBase64) | base64 -d > "$root/fetch.sh"
        RENDER_WEIGHT_GROUPS=ltx /bin/bash "$root/fetch.sh" "$root" "$root/weights.txt"
        rm -f /workspace/.h3-env-ready
        (
        \(original)
        ) &
        kit=$!
        while [[ ! -f /workspace/.h3-env-ready ]]; do kill -0 "$kit" || exit 1; sleep 1; done
        while IFS='|' read -r group path digest source; do
            dest="/workspace/runpod-slim/ComfyUI/models/$path"
            mkdir -p "$(dirname "$dest")"
            if [[ -e $dest && ! -L $dest ]]; then echo "$digest  $dest" | sha256sum -c -; continue; fi
            ln -sfn "$root/$path" "$dest"
        done < "$root/weights.txt"
        wait "$kit"
        """
    }

    /// The boot command fetches the private H3 kit with `$HF_TOKEN`. RunPod strips a variable named `HF_TOKEN` from
    /// pods created through the API (2026-12-11: every other template secret arrived), so the boot failed with 401
    /// and the guard stopped the pod. The H3 Lab template also carries the Hub token reference as
    /// `CONCEPTSTUDIO_HF_TOKEN`, which arrives, and the boot wrapper exports `HF_TOKEN` from it. The request itself
    /// sends no `env`: a pod created with one never got its pod-scoped RunPod key authorized, so the guard could
    /// not arm.
    static let hubTokenFallback = "CONCEPTSTUDIO_HF_TOKEN"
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

    var acceptsRefPackProbe: Bool?
    var watchdog: PodWatchdogStatus?
    var activity: String?
    var runningPromptID: String?
    var pendingPromptID: String?
    var completedPromptID: String?
    /// Why the pod guard has (or has not) found its stop command; read only by developer tracing.
    var stopProbe: String?

    private enum CodingKeys: String, CodingKey {
        case acceptsRefPackProbe = "accepts_refpack_probe"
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
