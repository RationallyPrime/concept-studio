import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import Testing

private struct TestRefPackEntry {
    let kind: RefPackMediaKind
    let latentShape: [Int]
    var visionShape: [Int]?
    var timestamps: [Double]?
}

private actor FakeReferenceAssetAgent: PodAgent {
    private(set) var uploads: [(stage: String, name: String, data: Data)] = []
    private(set) var starts: [(service: String, gpus: [Int], params: JSONObject)] = []
    private(set) var stops: [String] = []
    private let outputs: [String: Data]
    private let logText: String

    init(outputs: [String: Data], logText: String) {
        self.outputs = outputs
        self.logText = logText
    }

    func upload(name: String, fileName: String, from file: URL, size: Int64) async throws {
        try uploads.append((name, fileName, Data(contentsOf: file)))
    }

    func plan() -> TrainingPlan {
        TrainingPlan(mode: "sequential", caption: .init(gpus: [0]), train: .init(gpus: [0]))
    }

    func services() -> [AgentService] {
        GPUWorkspace.serviceTitles.keys.sorted().map { name in
            let started = starts.last { $0.service == name }
            return AgentService(
                name: name, state: started == nil ? "idle" : "exited", groupAlive: false,
                runID: started?.params["run_id"]?.stringValue, available: true, supportsHFToken: true
            )
        }
    }

    func start(_ service: String, gpus: [Int], params: JSONObject) {
        starts.append((service, gpus, params))
    }

    func stop(_ service: String) {
        stops.append(service)
    }

    func runLog(runID: String) -> String {
        logText
    }

    func latest(runID: String) -> TrainingPoint? {
        nil
    }

    func history(runID: String) -> [TrainingPoint] {
        []
    }

    func runFiles(runID: String) -> [RunFile] {
        outputs.keys.sorted().map { path in
            let data = outputs[path]!
            return RunFile(path: path, size: data.count, sha256: sha256(data), modifiedAt: Date())
        }
    }

    func download(runID: String, path: String, to destination: URL) throws {
        guard let data = outputs[path] else { throw StudioError.message("Missing test file \(path)") }
        try data.write(to: destination)
    }
}

private struct WatchdogBlockedTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let body = Data(#"{"error":{"code":"watchdog_triggered","message":"Budget reached"}}"#.utf8)
        return HTTPResponse(status: 409, headers: ["content-type": "application/json"], body: body)
    }
}

private func float32Bytes(_ values: [Float]) -> Data {
    var data = Data(capacity: values.count * 4)
    for value in values {
        var bits = value.bitPattern.littleEndian
        withUnsafeBytes(of: &bits) { data.append(contentsOf: $0) }
    }
    return data
}

private func writeRefPackFixture(
    to url: URL,
    name: String,
    target: String,
    entries: [TestRefPackEntry]
) throws {
    var tensors: [String: SafetensorsTensor] = [:]
    var entryObjects: [JSONValue] = []
    for (index, entry) in entries.enumerated() {
        var obj: JSONObject = ["kind": .string(entry.kind.rawValue)]
        if entry.kind == .audio {
            let key = "references.\(index).audio_latent"
            tensors[key] = SafetensorsTensor(
                dtype: "F32", shape: entry.latentShape,
                data: float32Bytes([Float](repeating: 0.25, count: entry.latentShape.reduce(1, *)))
            )
            obj["audio_latent_key"] = .string(key)
            obj["ref_audio_t"] = .int(entry.latentShape.last ?? 1)
            obj["duration_seconds"] = .double(Double(entry.latentShape.last ?? 40) / 40.0)
            obj["source_sample_rate"] = .int(32000)
            obj["vae_sample_rate"] = .int(32000)
        } else {
            let latentKey = "references.\(index).latent"
            tensors[latentKey] = SafetensorsTensor(
                dtype: "F32", shape: entry.latentShape,
                data: float32Bytes([Float](repeating: 0.5, count: entry.latentShape.reduce(1, *)))
            )
            obj["latent_key"] = .string(latentKey)
            if let visionShape = entry.visionShape {
                let visionKey = "references.\(index).vision"
                tensors[visionKey] = SafetensorsTensor(
                    dtype: "F32", shape: visionShape,
                    data: float32Bytes([Float](repeating: 0.5, count: visionShape.reduce(1, *)))
                )
                obj["vision_key"] = .string(visionKey)
            }
            if entry.kind == .video {
                obj["timestamps"] = .array((entry.timestamps ?? [0.0, 0.5]).map(JSONValue.double))
                obj["frame_count"] = .int(22)
                obj["fps"] = .double(24.0)
                obj["original_resampled_frames"] = .int(22)
                obj["frame_policy"] = .string("pad final frame")
            }
        }
        entryObjects.append(.object(obj))
    }
    let manifest: JSONValue = .object([
        "format": .string("bexplains.refpack"), "version": .int(1),
        "name": .string(name), "target": .string(target),
        "source_target": .string("h3_video"),
        "encoder_class": .string("minimax_h3.MiniMaxH3VideoVAE"),
        "entries": .array(entryObjects),
    ])
    try SafetensorsFile(
        metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()],
        tensors: tensors
    ).write(to: url)
}

private func writeTestWAV(to url: URL, sampleRate: Double, leadingSilence: Double, toneSeconds: Double) throws {
    let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1)!
    let file = try AVAudioFile(
        forWriting: url, settings: format.settings, commonFormat: .pcmFormatFloat32, interleaved: false
    )
    let silenceFrames = Int(leadingSilence * sampleRate)
    let totalFrames = silenceFrames + Int(toneSeconds * sampleRate)
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames))!
    buffer.frameLength = AVAudioFrameCount(totalFrames)
    let channel = buffer.floatChannelData![0]
    for idx in 0 ..< silenceFrames {
        channel[idx] = 0
    }
    for idx in silenceFrames ..< totalFrames {
        channel[idx] = Float(0.4 * sin(2.0 * .pi * 440.0 * Double(idx) / sampleRate))
    }
    try file.write(from: buffer)
}

@Suite("Reference asset models and audit")
struct ReferenceAssetTests {
    @Test func roleDefaultsAndConceptTypeMappingRespectHumanVsCreatureRule() {
        #expect(RefPackRole.defaultRole(for: .facialIdentity) == .character)
        #expect(RefPackRole.defaultRole(for: .fullIdentity) == .character)
        #expect(RefPackRole.defaultRole(for: .characterDesign) == .subject)
        #expect(RefPackRole.defaultRole(for: .object) == .item)
        #expect(RefPackRole.defaultRole(for: .style) == .style)
        #expect(RefPackRole.defaultRole(for: .motion) == .motion)
        #expect(RefPackRole.defaultRole(for: .custom) == .subject)
        #expect(RefPackRole.character.guidance.localizedCaseInsensitiveContains("human"))
        #expect(RefPackRole.subject.guidance.localizedCaseInsensitiveContains("dragon"))
        #expect(RefPackRole.character.refModConceptType == "identity")
        #expect(RefPackRole.outfit.refModConceptType == "clothing")
        #expect(RefPackRole.location.refModConceptType == "background")
        #expect(RefPackRole.motion.refModConceptType == "pose_motion")
        #expect(RefPackRole.style.refModConceptType == "style")
        #expect(RefPackRole.audio.refModConceptType == "voice")
        #expect(RefPackRole.item.refModConceptType == "generic")
    }

    @Test func slugSanitizationEnforcesPodagentPattern() {
        #expect(ReferenceAssetSlug.sanitize("Violet Sorrengail!") == "violet-sorrengail")
        #expect(ReferenceAssetSlug.sanitize("tairn.references") == "tairn")
        #expect(ReferenceAssetSlug.sanitize("   ") == "concept")
        #expect(ReferenceAssetSlug.isValid("violet-sorrengail"))
        #expect(!ReferenceAssetSlug.isValid("scene.references"))
        #expect(!ReferenceAssetSlug.isValid("-bad"))
        #expect(!ReferenceAssetSlug.isValid("has space"))
    }

    @Test func tokenCalculatorMatchesUpstreamRefPackRefModAndAudioFormulas() {
        let square = ReferenceTokenCalculator.estimateStill(
            width: 1024, height: 1024, referenceMegapixels: 0.3, refModResolution: 1024
        )
        #expect(square.refPackWidth == 544 && square.refPackHeight == 544 && square.refPackTokens == 289)
        #expect(square.refModWidth == 1024 && square.refModHeight == 1024 && square.refModTokens == 1024)

        let tiny = ReferenceTokenCalculator.estimateStill(width: 200, height: 200)
        #expect(tiny.refPackWidth == 320 && tiny.refModWidth == 320 && tiny.refPackTokens == 100)

        let padded = ReferenceTokenCalculator.alignRefPackVideoFrames(frameCount: 25, fps: 24, policy: .padFinalFrame)
        let trimmed = ReferenceTokenCalculator.alignRefPackVideoFrames(frameCount: 25, fps: 24, policy: .trimTail)
        #expect(padded == 39 && trimmed == 22)
        #expect(ReferenceTokenCalculator.refPackLatentFrames(alignedFrames: padded) == 12)
        #expect(ReferenceTokenCalculator.refPackLatentFrames(alignedFrames: trimmed) == 7)
        #expect(ReferenceTokenCalculator.estimateAudioTokens(durationSeconds: 4.0) == 320)

        let summary = ReferenceTokenCalculator.budgetSummary(
            estimates: Array(repeating: square, count: 6), audioDurationSeconds: 4.0
        )
        #expect(summary.refPackTotalTokens == 6 * 289 + 320 && !summary.exceedsH3Ceiling)
        #expect(summary.refModTotalTokens == 6 * 1024 + 320 && summary.exceedsRefModCeiling)
    }

    @Test func faceAuditFiltersSoloMatchesAndClassifiesAnglesFromFivePoints() {
        let violet = FaceIdentityScore(trigger: "VIOLET", similarity: 0.55, band: .match)
        let xaden = FaceIdentityScore(trigger: "XADEN", similarity: 0.51, band: .match)
        let batch = FaceRecognitionBatch(
            samples: [
                "solo.png": FaceRecognitionResult(faces: [RecognizedFace(box: .zero, scores: [violet])]),
                "duo.png": FaceRecognitionResult(faces: [
                    RecognizedFace(box: .zero, scores: [violet]),
                    RecognizedFace(box: .zero, scores: [xaden]),
                ]),
                "wrong.png": FaceRecognitionResult(faces: [RecognizedFace(box: .zero, scores: [xaden])]),
                "review.png": FaceRecognitionResult(
                    faces: [RecognizedFace(box: .zero, scores: [violet])], reviewReason: "Blurry"
                ),
            ],
            referenceWarnings: [:]
        )
        #expect(ReferenceFaceAudit.soloMatchSampleIDs(from: batch, trigger: "VIOLET") == ["solo.png"])

        let front = [
            CGPoint(x: 40, y: 50), CGPoint(x: 80, y: 50), CGPoint(x: 61, y: 72),
            CGPoint(x: 46, y: 92), CGPoint(x: 74, y: 92),
        ]
        let threeQuarter = [
            CGPoint(x: 40, y: 50), CGPoint(x: 80, y: 50), CGPoint(x: 70, y: 72),
            CGPoint(x: 48, y: 92), CGPoint(x: 76, y: 92),
        ]
        let profile = [
            CGPoint(x: 40, y: 50), CGPoint(x: 80, y: 50), CGPoint(x: 78, y: 72),
            CGPoint(x: 52, y: 92), CGPoint(x: 78, y: 92),
        ]
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: front) == .front)
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: threeQuarter) == .threeQuarter)
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: profile) == .profile)
        #expect(ReferenceFaceAudit.summarizeAngles([.front, .front, .front, .front]).guidanceNote != nil)
    }

    @Test func audioAuditFlagsLeadingSilenceOverQuarterSecond() throws {
        let dir = temporaryTestDirectory("refasset-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let silentURL = dir.appendingPathComponent("delayed.wav")
        try writeTestWAV(to: silentURL, sampleRate: 16000, leadingSilence: 0.45, toneSeconds: 1.0)
        let silentAudit = try AudioReferenceAudit.inspect(url: silentURL)
        #expect(silentAudit.hasLeadingSilenceWarning && silentAudit.leadingSilenceSeconds >= 0.40)
        #expect(silentAudit.leadingSilenceWarning?.contains("t = 0.0 s") == true)

        let crispURL = dir.appendingPathComponent("crisp.wav")
        try writeTestWAV(to: crispURL, sampleRate: 16000, leadingSilence: 0.05, toneSeconds: 1.0)
        let crispAudit = try AudioReferenceAudit.inspect(url: crispURL)
        #expect(!crispAudit.hasLeadingSilenceWarning && crispAudit.leadingSilenceSeconds <= 0.10)
    }

    @Test func projectAppStateDecodesLegacyJSONAndRoundTripsReferenceAssets() throws {
        let legacyJSON = Data("""
        {"dataset":{"isPrivate":true,"repo":"u/d"},"datasetRevision":"a","includeUncaptioned":false,"notSure":{}}
        """.utf8)
        let legacy = try JSONDecoder().decode(ProjectAppState.self, from: legacyJSON)
        #expect(legacy.referenceConfigs.isEmpty && legacy.builtReferenceAssets.isEmpty)

        var state = ProjectAppState()
        state.referenceConfigs["TAIRN"] = ConceptReferenceConfig(
            role: .subject, referenceDescription: "Obsidian dragon.", selectedMediaNames: ["tairn_01.png"]
        )
        let receipt = ReferenceAssetReceipt(
            slug: "tairn", name: "TAIRN", trigger: "TAIRN", role: .subject, conceptType: "identity",
            description: "Obsidian dragon.", visualTokensRefpack: 289, visualTokensRefmod: 1024,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/tairn.safetensors",
                format: "bexplains.refpack", formatVersion: 1, target: "h3", entryCount: 1,
                entryKinds: [.image], tokens: 289, sizeBytes: 4096, sha256: String(repeating: "a", count: 64)
            )],
            createdAt: "2026-11-30T21:15:00Z"
        )
        state.builtReferenceAssets = [BuiltReferenceAsset(
            buildID: "refasset-001", slug: "tairn", trigger: "TAIRN",
            relativeDirectory: ".conceptstudio/reference-assets/tairn/refasset-001",
            receipt: receipt, createdAt: Date(timeIntervalSince1970: 1_764_537_300)
        )]
        let decoded = try JSONDecoder().decode(ProjectAppState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }
}

@Suite("Reference asset wire contract and scene bundler")
struct ReferenceAssetPipelineTests {
    @Test func wireContractManifestAndCanonicalReceiptMatchPodagentSchema() throws {
        let manifest = ReferenceAssetManifest(
            slug: "violet-sorrengail", name: "Violet Sorrengail", trigger: "VIOLET",
            role: .character, conceptType: "identity", description: "Silver-tipped dark hair.",
            formats: ["refpack", "refmod"], referenceMegapixels: 0.3, refModResolution: 1024,
            refModMaxTokens: 5120, refModBackgroundRetention: 0.0, videoFramePolicy: .padFinalFrame,
            sources: [
                ReferenceAssetManifestSource(
                    filename: "s0001.png", kind: .image, maskFilename: "m0001.png", originalName: "v1.png"
                ),
                ReferenceAssetManifestSource(filename: "a0001.wav", kind: .audio, originalName: "v.wav"),
            ]
        )
        let encoded = try JSONValue(parsing: JSONEncoder().encode(manifest)).objectValue
        #expect(encoded?["schema_version"]?.intValue == 1 && encoded?["concept_type"]?.stringValue == "identity")
        #expect(encoded?["video_frame_policy"]?.stringValue == "pad final frame")
        #expect(encoded?["refmod_budget_policy"]?.stringValue == "error")

        let receiptJSON = Data("""
        {
          "schema_version": 1, "slug": "violet-sorrengail", "name": "Violet Sorrengail", "trigger": "VIOLET",
          "role": "character", "concept_type": "identity", "description": "Silver-tipped dark hair.",
          "model_family": "minimax-h3", "vae_source_repo": "Comfy-Org/MiniMax-H3",
          "vae_source_revision": "e5eb578a89295337b8ff433a035929ce0279e0b6",
          "video_vae_file": "vae/minimax_h3_video_vae_fp16.safetensors",
          "audio_vae_file": "vae/minimax_h3_audio_vae_fp32.safetensors",
          "reference_megapixels": 0.3, "refmod_resolution": 1024, "refmod_masked": true,
          "refmod_background_retention": 0.0, "visual_tokens_refpack": 1536, "visual_tokens_refmod": 3072,
          "audio_tokens": 320, "preview_path": "preview.png", "sources": [], "warnings": [],
          "artifacts": [
            {"kind":"refpack_visual","path":"refpack/violet-sorrengail.safetensors","format":"bexplains.refpack",
             "format_version":1,"target":"h3","entry_count":1,"entry_kinds":["image"],"tokens":289,
             "size_bytes":123456,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
            {"kind":"refmod","path":"refmod/violet-sorrengail.safetensors","format":"minimax_h3_refmod",
             "format_version":5,"target":"minimax-h3","entry_count":2,"entry_kinds":["image","audio"],
             "tokens":1344,"size_bytes":98765,
             "sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}
          ],
          "created_at": "2026-11-30T21:15:00Z"
        }
        """.utf8)
        let receipt = try JSONDecoder().decode(ReferenceAssetReceipt.self, from: receiptJSON)
        #expect(receipt.slug == "violet-sorrengail" && receipt.artifacts.count == 2)
        #expect(receipt.artifacts[0].path == "refpack/violet-sorrengail.safetensors")
        #expect(receipt.artifacts[0].sizeBytes == 123_456 && receipt.artifacts[1].entryKinds == [.image, .audio])
    }

    @Test func safetensorsSceneBundlerDeduplicatesAssignsSubjectIDsAndWritesValidContainer() throws {
        let dir = temporaryTestDirectory("refasset-bundler")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let violetURL = dir.appendingPathComponent("violet.safetensors")
        let tairnURL = dir.appendingPathComponent("tairn.safetensors")
        let daggerURL = dir.appendingPathComponent("dagger.safetensors")
        let flightURL = dir.appendingPathComponent("flight.safetensors")
        let audioURL = dir.appendingPathComponent("violet-audio.safetensors")
        try writeRefPackFixture(to: violetURL, name: "violet", target: "h3", entries: [
            TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 64, 64, 3]),
            TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 6], visionShape: [1, 64, 96, 3]),
        ])
        try writeRefPackFixture(to: tairnURL, name: "tairn", target: "h3", entries: [
            TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 64, 64, 3]),
        ])
        try writeRefPackFixture(to: daggerURL, name: "dagger", target: "h3", entries: [
            TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 2, 2], visionShape: [1, 32, 32, 3]),
        ])
        try writeRefPackFixture(to: flightURL, name: "flight", target: "h3_video", entries: [
            TestRefPackEntry(
                kind: .video, latentShape: [1, 24, 7, 4, 4], visionShape: [2, 64, 64, 3], timestamps: [0.0, 0.5]
            ),
        ])
        try writeRefPackFixture(to: audioURL, name: "violet-audio", target: "h3_video", entries: [
            TestRefPackEntry(kind: .audio, latentShape: [1, 32, 2, 160]),
        ])

        let bundleURL = dir.appendingPathComponent("parapet-scene.references.safetensors")
        let mapURL = dir.appendingPathComponent("parapet-scene.reference-map.json")
        let map = try ReferenceAssetSafetensors.assembleSceneBundle(
            entries: [
                SceneBundleEntryInput(fileURL: violetURL, role: .character, description: "Violet Sorrengail"),
                SceneBundleEntryInput(fileURL: violetURL, role: .character, description: "Duplicate Violet"),
                SceneBundleEntryInput(fileURL: tairnURL, role: .subject, description: "Black dragon"),
                SceneBundleEntryInput(fileURL: daggerURL, role: .item, description: "Alloy dagger"),
                SceneBundleEntryInput(fileURL: flightURL, role: .motion, description: "Banking flight"),
                SceneBundleEntryInput(fileURL: audioURL, role: .audio, description: "Violet voice"),
            ],
            outputURL: bundleURL,
            writeMapURL: mapURL
        )

        #expect(map.deduplicatedCount == 1 && map.target == "h3_video" && map.hasAudioRef)
        #expect(map.allowRawPromptWarning == nil && map.audioTokens == 320)
        let violetGroup = try #require(map.groups.first { $0.name == "violet" })
        let tairnGroup = try #require(map.groups.first { $0.name == "tairn" })
        let daggerGroup = try #require(map.groups.first { $0.name == "dagger" })
        #expect(violetGroup.roleID == 1 && violetGroup.subjectID == 1)
        #expect(violetGroup.mediaTags == ["<Picture 1>", "<Picture 2>"])
        #expect(tairnGroup.roleID == 2 && tairnGroup.subjectID == 2 && tairnGroup.mediaTags == ["<Picture 3>"])
        #expect(daggerGroup.roleID == 1 && daggerGroup.subjectID == 3 && daggerGroup.mediaTags == ["<Picture 4>"])
        #expect(map.groups.first { $0.name == "flight" }?.mediaTags == ["<Video 1>"])
        #expect(map.groups.first { $0.name == "violet-audio" }?.mediaTags == ["<Audio 1>"])

        let reopened = try SafetensorsFile.read(from: bundleURL)
        let rawMeta = try #require(reopened.metadata["bexplains_references"])
        let metaObj = try #require(JSONValue(parsing: rawMeta).objectValue)
        #expect(metaObj["format"]?.stringValue == "bexplains.references" && metaObj["version"]?.intValue == 1)
        #expect(reopened.tensors["groups.0.entries.1.vision"]?.shape == [1, 64, 96, 3])
        #expect(reopened.tensors["groups.4.entries.0.audio_latent"]?.shape == [1, 32, 2, 160])
        #expect(try JSONDecoder().decode(SceneReferenceMap.self, from: Data(contentsOf: mapURL)) == map)
        try verifyUpstreamPythonRefPacksRoundTrip(bundleURL: bundleURL, expectedReport: map.reportLines)
    }

    private func verifyUpstreamPythonRefPacksRoundTrip(bundleURL: URL, expectedReport: [String]) throws {
        guard let upstream = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_REFPACKS_UPSTREAM_DIR"],
              FileManager.default.fileExists(atPath: "\(upstream)/ComfyUI-RefPacks/storage.py"),
              FileManager.default.fileExists(atPath: "\(upstream)/ComfyUI-MiniMax-H3-RefPacks/core.py") else { return }
        let script = """
        import importlib.util, json, sys
        up, bundle = sys.argv[1], sys.argv[2]
        def load_pkg(name, path):
            spec = importlib.util.spec_from_file_location(
                name, path + "/__init__.py", submodule_search_locations=[path]
            )
            mod = importlib.util.module_from_spec(spec); sys.modules[name] = mod; spec.loader.exec_module(mod)
            return mod
        rp = load_pkg("bexplains_refpacks", up + "/ComfyUI-RefPacks")
        from bexplains_refpacks import storage
        spec = importlib.util.spec_from_file_location("h3rp_core", up + "/ComfyUI-MiniMax-H3-RefPacks/core.py")
        h3 = importlib.util.module_from_spec(spec); spec.loader.exec_module(h3)
        refs = storage.load_references(bundle)
        assert refs["target"] == "h3_video" and len(refs["groups"]) == 5
        _, blocks, items, report = h3.assemble(refs, "<Character 1> and <Subject 2> hold <Item 1>.", "h3_video")
        assert len(blocks) == 6 and len(items) == 6
        raw = "subject_definitions:\\n<Subject 1>\\n\\noverall_soundscape:\\nDialogue."
        out, _, _, _ = h3.assemble(refs, raw, "h3_video", allow_raw_prompt=True)
        assert out == raw
        print(json.dumps(report.splitlines()))
        """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        proc.arguments = [
            "uv", "run", "--no-project", "--with", "torch", "--with", "safetensors",
            "python", "-c", script, upstream, bundleURL.path,
        ]
        let out = Pipe(), err = Pipe()
        proc.standardOutput = out
        proc.standardError = err
        try proc.run()
        proc.waitUntilExit()
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "Python RefPacks round-trip failed: \(stderr)")
        let stdout = out.fileHandleForReading.readDataToEndOfFile()
        let pythonLines = try JSONDecoder().decode([String].self, from: stdout)
        #expect(pythonLines == expectedReport)
    }

    @Test func safetensorsSceneBundlerEnforcesRoleMediaAndAllowRawPromptWarning() throws {
        let dir = temporaryTestDirectory("refasset-bundler-rules")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let stillURL = dir.appendingPathComponent("tairn.safetensors")
        let videoURL = dir.appendingPathComponent("flight.safetensors")
        try writeRefPackFixture(to: stillURL, name: "tairn", target: "h3", entries: [
            TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 64, 64, 3]),
        ])
        try writeRefPackFixture(to: videoURL, name: "flight", target: "h3_video", entries: [
            TestRefPackEntry(kind: .video, latentShape: [1, 24, 7, 4, 4], visionShape: [2, 64, 64, 3]),
        ])

        let silentMap = try ReferenceAssetSafetensors.assembleSceneBundle(
            entries: [SceneBundleEntryInput(fileURL: stillURL, role: .subject)],
            outputURL: dir.appendingPathComponent("silent.references.safetensors")
        )
        #expect(!silentMap.hasAudioRef && silentMap.target == "h3")
        #expect(silentMap.allowRawPromptWarning?.contains("Allow Raw Prompt") == true)

        let built = BuiltReferenceAsset(
            buildID: "b1", slug: "violet", trigger: "VIOLET", relativeDirectory: "assets/violet/b1",
            receipt: ReferenceAssetReceipt(
                slug: "violet", name: "Violet", role: .character, conceptType: "identity",
                artifacts: [
                    ReferenceAssetArtifact(
                        kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/violet.safetensors"
                    ),
                    ReferenceAssetArtifact(
                        kind: ReferenceAssetArtifact.kindRefPackAudio, path: "refpack/violet-audio.safetensors"
                    ),
                ]
            ),
            createdAt: Date()
        )
        let expanded = ReferenceAssetSafetensors.bundleInputs(for: [built], in: dir)
        #expect(expanded.map(\.role) == [.character, .audio])

        #expect(throws: Error.self) {
            _ = try ReferenceAssetSafetensors.assembleSceneBundle(
                entries: [SceneBundleEntryInput(fileURL: videoURL, role: .character)],
                outputURL: dir.appendingPathComponent("bad.references.safetensors")
            )
        }
        #expect(throws: Error.self) { _ = try SafetensorsFile.read(from: Data([1, 2, 3])) }
    }

    @MainActor @Test func cloudReferenceAssetBuildUploadsManifestMasksAudioAndDownloads() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let workspace = makeWorkspace(GPUTransport(), preferences)
        let projectDir = temporaryTestDirectory("refasset-project")
        defer { try? FileManager.default.removeItem(at: projectDir) }
        try FileManager.default.createDirectory(at: projectDir, withIntermediateDirectories: true)

        let imageURL = projectDir.appendingPathComponent("violet_01.png")
        let maskURL = projectDir.appendingPathComponent("violet_01_mask.png")
        let audioURL = projectDir.appendingPathComponent("violet_voice.wav")
        try Data("png".utf8).write(to: imageURL)
        try Data("mask".utf8).write(to: maskURL)
        try Data("wav".utf8).write(to: audioURL)

        let receipt = ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefpack: 289, visualTokensRefmod: 1024, audioTokens: 160,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.kindRefPackVisual, path: "refpack/violet.safetensors",
                format: "bexplains.refpack", formatVersion: 1, target: "h3", entryCount: 1,
                entryKinds: [.image], tokens: 289, sizeBytes: 7, sha256: sha256(Data("refpack".utf8))
            )],
            createdAt: "2026-11-30T21:15:00Z"
        )
        let receiptBytes = try JSONEncoder().encode(receipt)
        let agent = FakeReferenceAssetAgent(
            outputs: [
                "receipt.json": receiptBytes,
                "preview.png": Data("preview".utf8),
                "refpack/violet.safetensors": Data("refpack".utf8),
                "refmod/violet.safetensors": Data("refmod".utf8),
            ],
            logText: "[refasset] encoded 1/2 s0001.png (image)\n[refasset] complete violet"
        )
        #expect(workspace.referenceAssetUnavailableReason?.contains("Rent one") == true)
        workspace.pod = RentedPod(id: "pod-1", status: "RUNNING", cost: 0.89, gpu: .init(count: 1))
        workspace.agent = agent
        workspace.updateServiceState([
            AgentService(
                name: "build-reference-asset", state: "idle", groupAlive: false,
                available: true, supportsHFToken: true
            ),
        ])
        #expect(workspace.referenceAssetUnavailableReason == nil && workspace.referenceAssetHourlyRate == 0.89)

        let request = ReferenceAssetBuildRequest(
            slug: "violet", name: "VIOLET", trigger: "VIOLET",
            config: ConceptReferenceConfig(role: .character, selectedMediaNames: ["violet_01.png"]),
            visualInputs: [
                ReferenceAssetBuildInput(sampleID: "violet_01.png", fileURL: imageURL, kind: .image, maskURL: maskURL),
            ],
            audioInput: ReferenceAssetBuildInput(sampleID: "violet_voice.wav", fileURL: audioURL, kind: .audio)
        )
        let outcome = try await workspace.buildReferenceAsset(request, in: projectDir) { _ in }
        let uploads = await agent.uploads
        #expect(uploads.map(\.name) == ["s0001.png", "m0001.png", "a0001.wav", "manifest.json"])
        let start = try #require(await agent.starts.first)
        #expect(start.service == "build-reference-asset" && start.params["run_id"]?.stringValue == outcome.buildID)
        #expect(FileManager.default.fileExists(
            atPath: outcome.outputDirectory.appendingPathComponent("refpack/violet.safetensors").path
        ))
        #expect(!workspace.isBusy)
        #expect(ReferenceAssetBuildProgress.errorMessage(log: "[refasset] error: Over budget") == "Over budget")
    }

    @Test func podAgentClientSurfacesWatchdog409OnBuildReferenceAsset() async throws {
        let url = try #require(URL(string: "https://pod.example.invalid"))
        let client = PodAgentClient(baseURL: url, token: "tok", transport: WatchdogBlockedTransport())
        do {
            try await client.start("build-reference-asset", gpus: [0], params: ["run_id": .string("r1")])
            Issue.record("Expected 409 watchdog_triggered error")
        } catch {
            #expect(error.localizedDescription.localizedCaseInsensitiveContains("watchdog"))
        }
    }
}
