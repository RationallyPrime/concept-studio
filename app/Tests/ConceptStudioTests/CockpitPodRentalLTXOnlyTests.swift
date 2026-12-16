import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
import Synchronization
import Testing

extension CockpitPodRentalTests {
    @Test func ltxOnlyRentalCapturesGuardedBootInventoryReadinessAndCompatibleClipCapabilities() async throws {
        #expect(CockpitPodInventory.acceptedLTXTemplate?.isValid == true)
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
        rental.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
        rental.rentalProfile = .ltxOnly
        await rental.refreshOffers()
        let inventory = try #require(rental.inventory)
        #expect(inventory.templateID == LTXOnlyRentalWire.ltxTemplateID)
        #expect(inventory.expectedImage == LTXOnlyRentalWire.ltxImage)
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
        #expect(body["mounts"] == .object([:]))
        #expect(body["env"] == nil)
        #expect(body["ports"] == .array([.string("8188/http"), .string("8801/http")]))
        let command = try #require(body["cmd"]?.arrayValue?.first?.stringValue)
        try Self.verifyCapturedLTXOnlyCommand(command, template: inventory.template)

        try await Self.verifyLTXOnlyComfyReadiness()
        try await Self.verifyLTXOnlyFrozenClipCapabilities(from: command)

        // Stop, relaunch, reconnect, and resume keeping paired template + digest and single launch path.
        #expect(await rental.stop())
        #expect(rental.receipt?.stopped == true && !rental.mayBeBilling)
        #expect(rental.receipt?.templateID == LTXOnlyRentalWire.ltxTemplateID)
        #expect(rental.receipt?.expectedImage == LTXOnlyRentalWire.ltxImage)

        let reopened = CockpitPodRental(
            preferences: preferences,
            credentials: { "configured-key" },
            transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            queuedWork: { _ in false },
            isReadyForProfile: { _, profile in profile == .ltxOnly }
        )
        reopened.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
        #expect(reopened.rentalProfile == .ltxOnly)
        #expect(reopened.receipt?.resolvedTemplateID == LTXOnlyRentalWire.ltxTemplateID)
        #expect(reopened.receipt?.expectedImage == LTXOnlyRentalWire.ltxImage)
        await reopened.resume(reopened.quote(offer))
        #expect(reopened.status == "Running · LTX-2.5 ready" && reopened.mayBeBilling)
        let patch = try #require(await wire.requests.last { $0.httpMethod == "PATCH" })
        let patchData = try #require(patch.httpBody)
        let patchBody = try #require(JSONValue(parsing: patchData).objectValue)
        let patchCmd = try #require(patchBody["cmd"]?.arrayValue?.first?.stringValue)
        #expect(patchCmd.contains("RENDER_WEIGHT_GROUPS=ltx") && patchCmd.contains("start-comfy.sh"))
        #expect(!patchCmd.contains("boot-v2.sh"))
    }

    @Test func ltxOnlyRefusesUnsetSwappedOrMissingImageOnCreateAndResumeWithoutFallback() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }

        // 1. With no approved template the app cannot fall back to H3.
        let unconfigured = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire
        )
        unconfigured.ltxTemplate = nil
        unconfigured.rentalProfile = .ltxOnly
        await unconfigured.refreshOffers()
        #expect(unconfigured.inventory == nil && unconfigured.problem?.contains("concept-studio-render") == true)
        #expect(await wire.requests.isEmpty)

        // 2. Tag-only (unpinned) approval and H3 kit template are refused.
        let unpinned = CockpitPodRental(preferences: preferences, credentials: { "configured-key" }, transport: wire)
        unpinned.ltxTemplate = .init(
            templateID: LTXOnlyRentalWire.ltxTemplateID,
            image: "ghcr.io/rationallyprime/concept-studio-render:v1"
        )
        unpinned.rentalProfile = .ltxOnly
        await unpinned.refreshOffers()
        #expect(unpinned.inventory == nil && unpinned.problem?.contains("immutable image digest") == true)
        #expect(await wire.requests.isEmpty)

        // 3. Seed one valid offer, then prove missing or swapped image under the SAME templateID blocks create.
        let checker = CockpitPodRental(preferences: preferences, credentials: { "configured-key" }, transport: wire)
        checker.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
        checker.rentalProfile = .ltxOnly
        await checker.refreshOffers()
        let offer = try #require(checker.inventory?.offers.first)

        for (image, entrypoint): (String?, [String]?) in [
            (nil, ["/opt/render/start-render.sh"]),
            (LTXOnlyRentalWire.swappedLTXImage, ["/opt/render/start-render.sh"]),
            (LTXOnlyRentalWire.swappedLTXImage, nil),
        ] {
            await wire.setLTXTemplateImage(image)
            await wire.setLTXTemplateEntrypoint(entrypoint)
            await checker.rent(checker.quote(offer))
            #expect(checker.problem?.contains("image digest") == true)
            #expect(checker.receipt == nil && !checker.mayBeBilling)
        }
        #expect(await !(wire.requests).contains { $0.httpMethod == "POST" })

        // 4. Restore pinned image, rent & stop, then prove swapped/missing template or pod image blocks resume.
        await wire.setLTXTemplateImage(LTXOnlyRentalWire.ltxImage)
        await wire.setLTXTemplateEntrypoint(["/opt/render/start-render.sh"])
        let guarded = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) }, queuedWork: { _ in false },
            isReadyForProfile: { _, profile in profile == .ltxOnly }
        )
        guarded.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
        guarded.rentalProfile = .ltxOnly
        await guarded.refreshOffers()
        await guarded.rent(guarded.quote(offer))
        #expect(await guarded.stop())

        await wire.setLTXTemplateImage(LTXOnlyRentalWire.swappedLTXImage)
        await guarded.resume(guarded.quote(offer))
        #expect(guarded.problem?.contains("image digest") == true && guarded.receipt?.stopped == true)

        await wire.setLTXTemplateImage(nil)
        await guarded.resume(guarded.quote(offer))
        #expect(guarded.problem?.contains("image digest") == true && guarded.receipt?.stopped == true)

        await wire.setLTXTemplateImage(LTXOnlyRentalWire.ltxImage)
        await wire.setLTXPodImage(LTXOnlyRentalWire.swappedLTXImage)
        await guarded.resume(guarded.quote(offer))
        #expect(guarded.problem?.contains("different or missing image") == true && guarded.receipt?.stopped == true)
        #expect(await !(wire.requests).contains { $0.httpMethod == "PATCH" })

        // 5. Restore pod image, verify profile mismatch, missing secret, and declined licence all refuse cleanly.
        await wire.setLTXPodImage(LTXOnlyRentalWire.ltxImage)
        let h3Approval = CockpitRentalApproval(offer: offer, spendingLimit: 5, idleMinutes: 15, profile: .h3Only)
        await guarded.resume(h3Approval)
        #expect(guarded.problem?.contains("Remove it before switching") == true && guarded.receipt?.stopped == true)

        await wire.setLTXSecret(nil)
        await guarded.resume(guarded.quote(offer))
        #expect(guarded.problem?.contains("Hugging Face read secret") == true && guarded.receipt?.stopped == true)
        #expect(await !(wire.requests).contains { $0.httpMethod == "PATCH" })

        try await Self.verifyLicenceScoping(offer: offer, wire: wire)
    }

    @Test func startComfyPreservesH3BasePacksAndIsolatesLTXOnlyWithRealChecksums() throws {
        let root = temporaryTestDirectory("ltx-f02-start-comfy")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manifestURL = try #require(Bundle.module.url(forResource: "weights", withExtension: "txt"))
        let fetchURL = try #require(Bundle.module.url(forResource: "fetch-weights", withExtension: "sh"))
        let fullManifest = try String(contentsOf: manifestURL, encoding: .utf8)
        let payload = Data("verified-fixture-bytes\n".utf8)
        let digest = try LTXStartComfyHarness.sha256Hex(of: payload)
        let rewrittenLines = fullManifest.split(separator: "\n").map { line -> String in
            let parts = line.split(separator: "|")
            guard parts.count == 4, !line.hasPrefix("#") else { return String(line) }
            return "\(parts[0])|\(parts[1])|\(digest)|\(parts[3])"
        }
        let testManifest = root.appendingPathComponent("weights.txt")
        try (rewrittenLines.joined(separator: "\n") + "\n").write(to: testManifest, atomically: true, encoding: .utf8)

        // 1. RENDER_WEIGHT_GROUPS=ltx skips runtime-packs.txt, fetches only the 5 ltx| rows, and starts ComfyUI.
        let ltxRun = try LTXStartComfyHarness.runStartComfy(
            in: root.appendingPathComponent("ltx-good"),
            groups: "ltx",
            manifest: testManifest,
            fetchScript: fetchURL,
            payloadBytes: payload
        )
        #expect(ltxRun.status == 0)
        #expect(ltxRun.curlURLs.count == 5)
        #expect(ltxRun.curlURLs.allSatisfy { $0.contains("Lightricks/LTX-2.5/resolve/") })
        #expect(!ltxRun.curlURLs.contains { $0.contains("codeload.github.com") || $0.contains("MiniMax-H3") })
        #expect(ltxRun.comfyArgs?.contains("main.py --listen 0.0.0.0 --port 8188") == true)
        #expect(FileManager.default.fileExists(atPath: ltxRun.slimComfy.path))

        // 2. Corrupted bytes halt start-comfy.sh before publishing weights or starting ComfyUI.
        let badRun = try LTXStartComfyHarness.runStartComfy(
            in: root.appendingPathComponent("ltx-bad"),
            groups: "ltx",
            manifest: testManifest,
            fetchScript: fetchURL,
            payloadBytes: Data("corrupted-bytes\n".utf8)
        )
        #expect(badRun.status != 0)
        #expect(badRun.comfyArgs == nil)
        #expect(!badRun.curlURLs.contains { $0.contains("codeload.github.com") })

        // 3. RENDER_WEIGHT_GROUPS=base preserves original H3 runtime-packs.txt loading and downloads zero LTX rows.
        let h3BaseRun = try LTXStartComfyHarness.runStartComfy(
            in: root.appendingPathComponent("h3-base"),
            groups: "base",
            manifest: testManifest,
            fetchScript: fetchURL,
            payloadBytes: payload
        )
        #expect(h3BaseRun.status == 0)
        #expect(h3BaseRun.curlURLs.contains { $0.contains("codeload.github.com/xmarre/Comfyui_Minimax_h3") })
        #expect(!h3BaseRun.curlURLs.contains { $0.contains("Lightricks/LTX-2.5") })
        #expect(h3BaseRun.comfyArgs?.contains("main.py --listen 0.0.0.0 --port 8188") == true)

        // 4. --runtime-packs-only still fetches runtime-packs.txt even if RENDER_WEIGHT_GROUPS=ltx.
        let packsOnly = try LTXStartComfyHarness.runStartComfy(
            in: root.appendingPathComponent("packs-only"),
            groups: "ltx",
            arguments: ["--runtime-packs-only"],
            manifest: testManifest,
            fetchScript: fetchURL,
            payloadBytes: payload
        )
        #expect(packsOnly.status == 0)
        #expect(packsOnly.curlURLs.contains { $0.contains("codeload.github.com/xmarre/Comfyui_Minimax_h3") })
        #expect(packsOnly.comfyArgs == nil)
    }

    @Test func ltxOnlyCancelledStartupAndUnverifiedBootLeaveNoHiddenCharge() async throws {
        let wire = LTXOnlyRentalWire()
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let clock = Mutex(Date())

        let preCancel = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            clock: { clock.withLock { $0 } }
        )
        preCancel.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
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

        await wire.setLostCreateResponse(true)
        let unconfirmed = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            clock: { clock.withLock { $0 } },
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, _ in false }
        )
        unconfirmed.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
        unconfirmed.rentalProfile = .ltxOnly
        await unconfirmed.refreshOffers()
        await unconfirmed.rent(unconfirmed.quote(offer))
        #expect(unconfirmed.receipt?.id == nil && unconfirmed.mayBeBilling)
        await wire.setLostCreateResponse(false)
        await unconfirmed.refresh()
        #expect(unconfirmed.receipt?.id == "ltxpod123" && unconfirmed.readyURL == nil)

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

        let h3Rental = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, profile in profile == .h3Only }
        )
        h3Rental.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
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

        let mixed = CockpitPodRental(
            preferences: preferences, credentials: { "configured-key" }, transport: wire,
            guardStatus: { _, policy in Self.armedGuard(policy) },
            isReadyForProfile: { _, profile in profile == .h3AndLTX }
        )
        mixed.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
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
        #expect(command.contains("start-comfy.sh"))
        #expect(!command.contains("h3-pod-kit") && !command.contains("boot-v2.sh"))
        #expect(!command.contains(".h3-env-ready") && !command.contains("minimax_h3"))

        let ltxBootScript = try CockpitPodProtection.ltxOnlyBoot(
            template: template, expectedImage: LTXOnlyRentalWire.ltxImage
        )
        let embeddedRows = try extractEmbeddedManifestRows(from: ltxBootScript)
        #expect(embeddedRows.count == 5)
        let revision = try #require(ModelTable.shared.row(id: "ltx-2.5")?.source.revision)
        for row in embeddedRows {
            let parts = row.split(separator: "|")
            try #require(parts.count == 4)
            #expect(parts[0] == "ltx" && parts[2].count == 64)
            #expect(parts[3] == "Lightricks/LTX-2.5/resolve/\(revision)/\(parts[1])")
        }

        // Execute the EXACT captured POST /v2/pods command through watchdog handoff -> real start-comfy.sh.
        let root = temporaryTestDirectory("ltx-f02-captured-cmd")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let verifiedRun = try LTXStartComfyHarness.runCapturedPodCommand(
            command, in: root.appendingPathComponent("pass"),
            payloadBytes: Data("fixture-ltx\n".utf8), trustAnyChecksum: true
        )
        #expect(verifiedRun.status == 0)
        #expect(verifiedRun.watchdogPolicy?.contains("control_digest") == true)
        #expect(verifiedRun.curlURLs.count == 5)
        #expect(verifiedRun.curlURLs.allSatisfy { $0.contains("Lightricks/LTX-2.5/resolve/\(revision)/") })
        #expect(!verifiedRun.curlURLs.contains { $0.contains("codeload.github.com") || $0.contains("MiniMax-H3") })
        #expect(verifiedRun.comfyArgs?.contains("main.py --listen 0.0.0.0 --port 8188") == true)

        // Same exact captured command with real shasum rejects mismatched bytes before starting ComfyUI.
        let mismatchRun = try LTXStartComfyHarness.runCapturedPodCommand(
            command, in: root.appendingPathComponent("mismatch"),
            payloadBytes: Data("wrong-bytes\n".utf8), trustAnyChecksum: false
        )
        #expect(mismatchRun.status != 0)
        #expect(mismatchRun.comfyArgs == nil)
        #expect(!mismatchRun.curlURLs.contains { $0.contains("codeload.github.com") })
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
        #expect(LTXReadinessTestProtocol.recordedPaths() == [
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
        rental.ltxTemplate = LTXOnlyRentalWire.approvedLTXTemplate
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
}
