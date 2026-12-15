import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Synchronization
import Testing

extension CockpitPodRentalTests {
    @Test func ltxOnlyRentalCapturesGuardedBootInventoryReadinessAndCompatibleClipCapabilities() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let readyProfiles = Mutex<[CockpitRentalProfile]>([])
        let rental = CockpitPodRental(
            preferences: preferences,
            credentials: { "configured-key" },
            transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            queuedWork: { _ in false },
            isReadyForProfile: { _, profile in
                readyProfiles.withLock { $0.append(profile) }
                return profile == .ltxOnly
            }
        )
        rental.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        rental.rentalProfile = .ltxOnly
        await rental.refreshOffers()
        let inventory = try #require(rental.inventory)
        #expect(inventory.templateID == LTXOnlyRentalWire.ltxTemplateID)
        #expect(inventory.profile == .ltxOnly)
        let offer = try #require(inventory.offers.first)
        let quoted = rental.quote(offer)
        #expect(quoted.profile == .ltxOnly)
        let quoteCopy = CockpitPodRentalSheet.approvalMessage(for: quoted)
        #expect(quoteCopy.contains("LTX-2.5 weights only (39.71 GB · no H3 downloads)"))
        #expect(!quoteCopy.contains("H3 Lab"))

        await rental.rent(quoted)
        #expect(rental.problem == nil)
        #expect(rental.status == "Running · LTX-2.5 ready")
        #expect(rental.readyURL?.absoluteString == "https://ltxpod123-8188.proxy.runpod.net")
        #expect(rental.renderLease?.id == "ltxpod123")
        #expect(readyProfiles.withLock { $0 } == [.ltxOnly])

        let create = try #require(await wire.requests.first { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods" })
        let createBody = try #require(create.httpBody)
        let body = try #require(JSONValue(parsing: createBody).objectValue)
        #expect(body["templateId"]?.stringValue == LTXOnlyRentalWire.ltxTemplateID)
        #expect(body["env"] == nil)
        #expect(body["ports"] == .array([.string("8188/http"), .string("8801/http")]))
        let command = try #require(body["cmd"]?.arrayValue?.first?.stringValue)
        try Self.verifyCapturedLTXOnlyCommand(command, template: inventory.template)

        // Verify real CockpitComfyClient readiness checks LTXVDualCFGGuider without requiring H3 nodes.
        try await Self.verifyLTXOnlyComfyReadiness()

        // Verify a compatible frozen LTX clip passes capability checks against an LTX-only inventory.
        try await Self.verifyLTXOnlyFrozenClipCapabilities(from: command)

        // Stop, relaunch, reconnect, and resume keeping LTX-only template and guard.
        #expect(await rental.stop())
        #expect(rental.receipt?.stopped == true && !rental.mayBeBilling)
        #expect(rental.receipt?.templateID == LTXOnlyRentalWire.ltxTemplateID)

        let reopened = CockpitPodRental(
            preferences: preferences,
            credentials: { "configured-key" },
            transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            queuedWork: { _ in false },
            isReadyForProfile: { _, profile in profile == .ltxOnly }
        )
        reopened.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        #expect(reopened.rentalProfile == .ltxOnly)
        #expect(reopened.receipt?.resolvedProfile == .ltxOnly)
        #expect(reopened.receipt?.resolvedTemplateID == LTXOnlyRentalWire.ltxTemplateID)
        await reopened.resume(reopened.quote(offer))
        #expect(reopened.status == "Running · LTX-2.5 ready" && reopened.mayBeBilling)
        let patch = try #require(await wire.requests.last { $0.httpMethod == "PATCH" })
        let patchData = try #require(patch.httpBody)
        let patchBody = try #require(JSONValue(parsing: patchData).objectValue)
        let patchCmd = try #require(patchBody["cmd"]?.arrayValue?.first?.stringValue)
        #expect(patchCmd.contains("RENDER_WEIGHT_GROUPS=ltx") && !patchCmd.contains("boot-v2.sh"))
    }

    @Test func ltxOnlyRefusesMissingTemplateMissingGatingWrongTemplateAndDeclinedLicenceWithoutFallback() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }

        // 1. Missing approved LTX template refuses honestly with zero fallback to H3 template 9c1fsdxfq5.
        let unconfigured = CockpitPodRental(
            preferences: preferences,
            credentials: { "configured-key" },
            transport: wire
        )
        unconfigured.ltxTemplateID = nil
        unconfigured.rentalProfile = .ltxOnly
        await unconfigured.refreshOffers()
        #expect(unconfigured.inventory == nil)
        #expect(unconfigured.problem?.contains("concept-studio-render") == true)
        #expect(await wire.requests.isEmpty)

        // 2. Pointing LTX-only at the H3 boot-v2 template refuses isolation.
        let wrongTemplate = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire
        )
        wrongTemplate.ltxTemplateID = CockpitPodInventory.templateID
        wrongTemplate.rentalProfile = .ltxOnly
        await wrongTemplate.refreshOffers()
        #expect(wrongTemplate.inventory == nil)
        #expect(wrongTemplate.problem?.contains("cannot isolate LTX-2.5") == true)

        // 3. Missing CONCEPTSTUDIO_HF_TOKEN gating secret refuses before receipt or POST /v2/pods.
        await wire.setLTXSecret(nil)
        let missingSecret = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire
        )
        missingSecret.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        missingSecret.rentalProfile = .ltxOnly
        await missingSecret.refreshOffers()
        let offer = try #require(missingSecret.inventory?.offers.first)
        await missingSecret.rent(missingSecret.quote(offer))
        #expect(missingSecret.problem?.contains("Hugging Face read secret") == true)
        #expect(missingSecret.receipt == nil && !missingSecret.mayBeBilling)
        #expect(await !(wire.requests).contains { $0.httpMethod == "POST" })

        // 4. Stopped LTX-only pod refuses unguarded restart when secret disappears or profile switches to H3.
        await wire.setLTXSecret("{{ RUNPOD_SECRET_hf_token }}")
        let guarded = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) }, queuedWork: { _ in false },
            isReadyForProfile: { _, profile in profile == .ltxOnly }
        )
        guarded.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        guarded.rentalProfile = .ltxOnly
        await guarded.refreshOffers()
        await guarded.rent(guarded.quote(offer))
        #expect(await guarded.stop())

        let h3Approval = CockpitRentalApproval(offer: offer, spendingLimit: 5, idleMinutes: 15, profile: .h3Only)
        await guarded.resume(h3Approval)
        #expect(guarded.problem?.contains("Remove it before switching") == true && guarded.receipt?.stopped == true)

        await wire.setLTXSecret(nil)
        await guarded.resume(guarded.quote(offer))
        #expect(guarded.problem?.contains("Hugging Face read secret") == true && guarded.receipt?.stopped == true)
        #expect(await !(wire.requests).contains { $0.httpMethod == "PATCH" })

        // 5. ComputeService licence check asks ONLY for LTX-2.5 on LTX-only, and declining cancels cleanly.
        try await Self.verifyLicenceScoping(offer: offer, wire: wire)
    }

    @Test func ltxOnlyFetchScriptRequestsOnlyLTXRowsAndHaltsOnChecksumMismatch() throws {
        let root = temporaryTestDirectory("ltx-f02-fetch")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let manifestURL = try #require(Bundle.module.url(forResource: "weights", withExtension: "txt"))
        let scriptURL = try #require(Bundle.module.url(forResource: "fetch-weights", withExtension: "sh"))
        let fullManifest = try String(contentsOf: manifestURL, encoding: .utf8)
        let ltxRows = fullManifest.split(separator: "\n").map(String.init).filter { $0.hasPrefix("ltx|") }
        #expect(ltxRows.count == 5)

        // Build a synthetic manifest preserving every H3/base/enhance/etc. row plus 5 deterministic LTX test rows.
        let payload = Data("verified-ltx-bytes\n".utf8)
        let goodDigest = "816e6619c6c61314f4fc892cc3722b7d53c1555c6e59595c25296870ec391e41"
        let shaCheck = Process()
        let shaPipe = Pipe()
        shaCheck.executableURL = URL(fileURLWithPath: "/usr/bin/shasum")
        shaCheck.arguments = ["-a", "256"]
        let inPipe = Pipe()
        shaCheck.standardInput = inPipe
        shaCheck.standardOutput = shaPipe
        try shaCheck.run()
        inPipe.fileHandleForWriting.write(payload)
        try inPipe.fileHandleForWriting.close()
        shaCheck.waitUntilExit()
        let computedDigest = try #require(
            String(data: shaPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .split(separator: " ").first.map(String.init)
        )
        #expect(computedDigest.count == 64 && goodDigest.count == 64)

        let testLines = fullManifest.split(separator: "\n").map { line -> String in
            guard line.hasPrefix("ltx|") else { return String(line) }
            let parts = line.split(separator: "|")
            return "\(parts[0])|\(parts[1])|\(computedDigest)|\(parts[3])"
        }
        let testManifest = root.appendingPathComponent("weights.txt")
        try (testLines.joined(separator: "\n") + "\n").write(to: testManifest, atomically: true, encoding: .utf8)

        let stubBin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: stubBin, withIntermediateDirectories: true)
        let curlLog = root.appendingPathComponent("curl-urls.log")
        let sourceBytes = root.appendingPathComponent("payload.bin")
        try payload.write(to: sourceBytes)
        try Self.writeStubTools(in: stubBin, curlLog: curlLog, payloadFile: sourceBytes)

        // Pass 1: matching bytes -> only the 5 ltx| rows downloaded and published, zero H3 URLs requested.
        let modelsDir = root.appendingPathComponent("models-good")
        let pass = try Self.runFetch(script: scriptURL, models: modelsDir, manifest: testManifest, stubBin: stubBin)
        #expect(pass == 0)
        let requestedURLs = try String(contentsOf: curlLog, encoding: .utf8)
            .split(separator: "\n").map(String.init)
        #expect(requestedURLs.count == 5)
        #expect(requestedURLs.allSatisfy { $0.contains("Lightricks/LTX-2.5/resolve/") })
        #expect(!requestedURLs.contains { $0.contains("MiniMax-H3") || $0.contains("SeedVR2") })
        for row in ltxRows {
            let relPath = String(row.split(separator: "|")[1])
            #expect(FileManager.default.fileExists(atPath: modelsDir.appendingPathComponent(relPath).path))
        }

        // Pass 2: corrupted bytes -> checksum fails non-zero and never publishes the final model file.
        try Data("corrupted-bytes\n".utf8).write(to: sourceBytes)
        let badDir = root.appendingPathComponent("models-bad")
        let fail = try Self.runFetch(script: scriptURL, models: badDir, manifest: testManifest, stubBin: stubBin)
        #expect(fail != 0)
        let firstRelPath = String(ltxRows[0].split(separator: "|")[1])
        #expect(!FileManager.default.fileExists(atPath: badDir.appendingPathComponent(firstRelPath).path))
    }

    @Test func ltxOnlyCancelledStartupAndUnverifiedBootLeaveNoHiddenCharge() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())

        // 1. Pre-create cancellation during offer check creates no pod and records no receipt.
        let preCancel = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            clock: { clock.withLock { $0 } }
        )
        preCancel.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        preCancel.rentalProfile = .ltxOnly
        await preCancel.refreshOffers()
        let offer = try #require(preCancel.inventory?.offers.first)
        let cancelledTask = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            await preCancel.rent(preCancel.quote(offer))
        }
        await cancelledTask.value
        #expect(preCancel.receipt == nil && !preCancel.mayBeBilling)
        #expect(await !(wire.requests).contains { $0.httpMethod == "POST" })

        // 2. Lost create response recovers by name without duplicate POST, then stop ends billing cleanly.
        await wire.setLostCreateResponse(true)
        let unconfirmed = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            clock: { clock.withLock { $0 } },
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, _ in false }
        )
        unconfirmed.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        unconfirmed.rentalProfile = .ltxOnly
        await unconfirmed.refreshOffers()
        await unconfirmed.rent(unconfirmed.quote(offer))
        #expect(unconfirmed.receipt?.id == nil && unconfirmed.mayBeBilling)
        await wire.setLostCreateResponse(false)
        await unconfirmed.refresh()
        #expect(unconfirmed.receipt?.id == "ltxpod123" && unconfirmed.readyURL == nil)

        // 3. Unverified startup past the grace deadline stops the pod automatically.
        clock.withLock { $0.addTimeInterval(CockpitPodRental.guardStartupAllowance + 1) }
        await unconfirmed.refresh(userInitiated: true)
        #expect(!unconfirmed.mayBeBilling && unconfirmed.receipt?.stopped == true)
        #expect(unconfirmed.problem?.contains("LTX-2.5 Render did not confirm") == true)
        #expect(await (wire.requests).filter { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods" }.count == 1)
    }

    @Test func h3OnlyAndMixedRentalsPreserveOriginalTemplateAndAssets() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }

        // H3-only keeps template 9c1fsdxfq5 and boot-v2.sh with no LTX download.
        let h3Rental = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, profile in profile == .h3Only }
        )
        h3Rental.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        h3Rental.rentalProfile = .h3Only
        await h3Rental.refreshOffers()
        let h3Offer = try #require(h3Rental.inventory?.offers.first)
        await h3Rental.rent(h3Rental.quote(h3Offer))
        let h3Create = try #require(await wire.requests.last { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods" })
        let h3Data = try #require(h3Create.httpBody)
        let h3Body = try #require(JSONValue(parsing: h3Data).objectValue)
        let h3Cmd = try #require(h3Body["cmd"]?.arrayValue?.first?.stringValue)
        #expect(h3Body["templateId"]?.stringValue == CockpitPodInventory.templateID)
        #expect(h3Cmd.contains("boot-v2.sh") && !h3Cmd.contains("RENDER_WEIGHT_GROUPS=ltx"))
        #expect(h3Rental.status == "Running · H3 ready")
        #expect(await h3Rental.stop())
        await h3Rental.remove()

        // Mixed (H3 + LTX) keeps template 9c1fsdxfq5 and runs both LTX fetch and boot-v2.sh.
        let mixed = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, profile in profile == .h3AndLTX }
        )
        mixed.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        mixed.rentalProfile = .h3AndLTX
        await mixed.refreshOffers()
        await mixed.rent(mixed.quote(h3Offer))
        let mixedCreate = try #require(
            await wire.requests.last { $0.httpMethod == "POST" && $0.url?.path == "/v2/pods" }
        )
        let mixedData = try #require(mixedCreate.httpBody)
        let mixedBody = try #require(JSONValue(parsing: mixedData).objectValue)
        let mixedCmd = try #require(mixedBody["cmd"]?.arrayValue?.first?.stringValue)
        #expect(mixedBody["templateId"]?.stringValue == CockpitPodInventory.templateID)
        #expect(mixedCmd.contains("RENDER_WEIGHT_GROUPS=ltx") && mixedCmd.contains("boot-v2.sh"))
        #expect(mixed.status == "Running · H3 and LTX-2.5 ready")
    }
}

private extension CockpitPodRentalTests {
    nonisolated static func armedGuard(_ policy: CockpitPodProtection) -> CockpitPodGuardStatus {
        CockpitPodGuardStatus(
            podID: "ltxpod123",
            startsAtMilliseconds: policy.startsAtMilliseconds,
            observedAtMilliseconds: Int64(Date().timeIntervalSince1970 * 1000),
            state: "armed", reason: nil, spentUSD: policy.minimumSpentUSD,
            spendingLimitUSD: policy.spendingLimitUSD, hourlyRateUSD: policy.hourlyRateUSD,
            idleMinutes: policy.idleMinutes
        )
    }

    static func verifyCapturedLTXOnlyCommand(
        _ command: String, template: CockpitPodInventory.Template
    ) throws {
        #expect(command.hasPrefix(#"export HF_TOKEN="${HF_TOKEN:-${CONCEPTSTUDIO_HF_TOKEN:-}}""#))
        let guardStart = try #require(command.range(of: "exec python3 -u")?.lowerBound)
        let download = try #require(command.range(of: "RENDER_WEIGHT_GROUPS=ltx")?.lowerBound)
        #expect(guardStart < download)
        #expect(command.contains("pod_watchdog.py") && command.contains("compute_policy.py"))
        #expect(!command.contains("h3-pod-kit") && !command.contains("boot-v2.sh"))
        #expect(!command.contains(".h3-env-ready") && !command.contains("minimax_h3"))
        #expect(!command.contains("runtime-packs.txt"))

        let ltxBootScript = try CockpitPodProtection.ltxOnlyBoot(template: template)
        let embeddedRows = try extractEmbeddedManifestRows(from: ltxBootScript)
        #expect(embeddedRows.count == 5)
        let revision = try #require(ModelTable.shared.row(id: "ltx-2.5")?.source.revision)
        for row in embeddedRows {
            let parts = row.split(separator: "|")
            try #require(parts.count == 4)
            #expect(parts[0] == "ltx")
            #expect(parts[2].count == 64)
            #expect(parts[3] == "Lightricks/LTX-2.5/resolve/\(revision)/\(parts[1])")
        }

        let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let startComfy = repoRoot.appendingPathComponent("pod/images/render/start-comfy.sh")
        for args in [["-n", "-c", command], ["-n", "-c", ltxBootScript], ["-n", startComfy.path]] {
            let check = Process()
            check.executableURL = URL(fileURLWithPath: "/bin/bash")
            check.arguments = args
            try check.run()
            check.waitUntilExit()
            #expect(check.terminationStatus == 0)
        }
    }

    static func extractEmbeddedManifestRows(from script: String) throws -> [String] {
        let pattern = #"printf %s ([A-Za-z0-9+/=]+) \| base64 -d > "\$ltx_dir/weights\.txt""#
        let regex = try NSRegularExpression(pattern: pattern)
        let range = NSRange(script.startIndex ..< script.endIndex, in: script)
        let match = try #require(regex.firstMatch(in: script, range: range))
        let b64Range = try #require(Range(match.range(at: 1), in: script))
        let decoded = try #require(Data(base64Encoded: String(script[b64Range])))
        return try #require(String(data: decoded, encoding: .utf8))
            .split(separator: "\n").map(String.init)
    }

    static func verifyLTXOnlyComfyReadiness() async throws {
        let session = LTXReadinessTestProtocol.session(replies: [
            .init(body: #"{"LTXVDualCFGGuider":{"input":{"required":{}}}}"#),
            .init(body: #"{}"#),
            .init(body: #"{}"#),
        ])
        defer { session.invalidateAndCancel() }
        let baseURL = try #require(URL(string: "https://ltxpod123-8188.proxy.runpod.net"))
        let client = try CockpitComfyClient(baseURL: baseURL, session: session)
        #expect(try await client.isReady(for: .ltxOnly))
        #expect(try await !(client.isReady(for: .h3Only)))
        #expect(try await !(client.isReady(for: .h3AndLTX)))
        let paths = LTXReadinessTestProtocol.recordedPaths()
        #expect(paths == [
            "/object_info/LTXVDualCFGGuider",
            "/object_info/MMH3GenerateTakes",
            "/object_info/MMH3GenerateTakes",
        ])
    }

    static func verifyLTXOnlyFrozenClipCapabilities(from command: String) async throws {
        let payload = try CockpitPodProtection.ltxInventoryPayload()
        let filenames = payload.rows
            .compactMap { $0.split(separator: "|")[1].split(separator: "/").last.map(String.init) }
        #expect(filenames.count == 5 && command.contains("RENDER_WEIGHT_GROUPS=ltx"))

        let f = try ExecutionFixture()
        defer { f.clean() }
        var scene = try #require(f.project.scenes.first)
        scene.shots[0].setRenderModel(.ltx25)
        let take = try await f.project.freezeTake(
            scene: scene, shot: scene.shots[0], plan: ShotPlan(writtenShot: "A matte cube slides across the table."),
            catalog: .bundled()
        ) { _ in throw CancellationError() }

        var info: JSONObject = [:]
        for (_, entry) in take.request.graph.pairs {
            let node = try #require(entry.objectValue)
            let kind = try #require(node["class_type"]?.stringValue)
            let input = try #require(node["inputs"]?.objectValue)
            var fields: JSONObject = [:]
            for name in input.keys where !name.contains(".") {
                if kind == "UNETLoader", name == "unet_name" {
                    fields[name] =
                        .array([.array(filenames.filter { $0.contains("transformer") }.map(JSONValue.string))])
                } else if kind == "CLIPLoader", name == "clip_name" {
                    fields[name] = .array([.array(filenames.filter { $0.contains("gemma") }.map(JSONValue.string))])
                } else if kind == "VAELoader", name == "vae_name" {
                    fields[name] = .array([.array(filenames.filter { $0.contains("-vae-") }.map(JSONValue.string))])
                } else if kind == "LatentUpscaleModelLoader", name == "model_name" {
                    fields[name] = .array([.array(filenames.filter { $0.contains("upscaler") }.map(JSONValue.string))])
                } else {
                    fields[name] = .array([.string("STRING")])
                }
            }
            if kind == "SaveVideo" {
                fields["format"] = try JSONValue(parsing: """
                ["COMFY_DYNAMICCOMBO_V3",{"options":[{"key":"mp4","inputs":{"required":{"codec":[["auto"]]}}}]}]
                """)
            }
            info[kind] = .object(["input": .object(["required": .object(fields)])])
        }
        try ProductionGraphCapabilities.validate(take, info: info)
        info["UNETLoader"] = .object(["input": .object(["required": .object(["unet_name": .array([.array([])])])])])
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(take, info: info) }
    }

    static func verifyLicenceScoping(offer: GPUOffer, wire: LTXOnlyRentalWire) async throws {
        let (prefs, suite) = try temporaryPreferences()
        defer { prefs.removePersistentDomain(forName: suite) }
        let dir = temporaryTestDirectory("ltx-f02-licence")
        defer { try? FileManager.default.removeItem(at: dir) }
        let rental = CockpitPodRental(preferences: prefs, credentials: { "configured-key" }, transport: wire)
        rental.ltxTemplateID = LTXOnlyRentalWire.ltxTemplateID
        let store = ComputeStore(preferences: prefs, url: dir.appending(path: "compute.json"))
        let gpu = makeWorkspace(wire, prefs)
        let compute = ComputeService(gpu: gpu, rental: rental, store: store)
        let ltxRow = try #require(gpu.modelTable.row(id: "ltx-2.5"))
        var presented: [ModelRow.License] = []
        compute.presentLicenceNotice = { presented.append($0); return false }
        let ltxApproval = CockpitRentalApproval(offer: offer, spendingLimit: 5, idleMinutes: 15, profile: .ltxOnly)
        await compute.renderStart(ltxApproval, resume: false, confirmSwapOnly: true)
        #expect(presented == [ltxRow.license])
        #expect(rental.receipt == nil)
    }

    static func writeStubTools(in bin: URL, curlLog: URL, payloadFile: URL) throws {
        let curl = """
        #!/bin/bash
        out=""
        url=""
        while (( $# > 0 )); do
            case "$1" in
                --output|-o) out="$2"; shift 2 ;;
                -H) shift 2 ;;
                --retry) shift 2 ;;
                http://*|https://*) url="$1"; shift ;;
                *) shift ;;
            esac
        done
        echo "$url" >> "\(curlLog.path)"
        cp "\(payloadFile.path)" "$out"
        """
        let sha = """
        #!/bin/bash
        exec /usr/bin/shasum -a 256 "$@"
        """
        for (name, body) in [("curl", curl), ("sha256sum", sha)] {
            let file = bin.appendingPathComponent(name)
            try body.write(to: file, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
    }

    static func runFetch(script: URL, models: URL, manifest: URL, stubBin: URL) throws -> Int32 {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [script.path, models.path, manifest.path]
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = stubBin.path + ":" + (env["PATH"] ?? "/usr/bin:/bin")
        env["RENDER_WEIGHT_GROUPS"] = "ltx"
        env["HF_TOKEN"] = "fixture-token"
        process.environment = env
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }
}
