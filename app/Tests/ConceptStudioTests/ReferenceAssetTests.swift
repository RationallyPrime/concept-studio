import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import ShotsMedia
import Testing

private struct TestRefPackEntry {
    let kind: RefPackMediaKind
    let latentShape: [Int]
    var visionShape: [Int]?
    var timestamps: [Double]?
}

private let upstreamRefPacksDirectory: String? = {
    guard let upstream = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_REFPACKS_UPSTREAM_DIR"],
          FileManager.default.fileExists(atPath: "\(upstream)/ComfyUI-RefPacks/storage.py"),
          FileManager.default.fileExists(atPath: "\(upstream)/ComfyUI-MiniMax-H3-RefPacks/core.py") else { return nil }
    return upstream
}()

private struct WatchdogBlockedTransport: HTTPTransport {
    func send(_ request: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(
            status: 409,
            headers: ["content-type": "application/json"],
            body: Data(#"{"error":{"code":"watchdog_triggered","message":"Budget reached"}}"#.utf8)
        )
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

private func writeRefPackFixture(to url: URL, name: String, target: String, entries: [TestRefPackEntry]) throws {
    var tensors: [String: SafetensorsTensor] = [:]
    let entryObjects: [JSONValue] = entries.enumerated().map { index, entry in
        var obj: JSONObject = ["kind": .string(entry.kind.rawValue)]
        let fillValue: Float = entry.kind == .audio ? 0.25 : 0.5
        let fill = float32Bytes([Float](repeating: fillValue, count: entry.latentShape.reduce(1, *)))
        if entry.kind == .audio {
            let key = "references.\(index).audio_latent"
            tensors[key] = SafetensorsTensor(dtype: "F32", shape: entry.latentShape, data: fill)
            obj["audio_latent_key"] = .string(key)
            obj["ref_audio_t"] = .int(entry.latentShape.last ?? 1)
            obj["duration_seconds"] = .double(Double(entry.latentShape.last ?? 40) / 40.0)
            obj["source_sample_rate"] = .int(32000)
            obj["vae_sample_rate"] = .int(32000)
        } else {
            let latentKey = "references.\(index).latent"
            tensors[latentKey] = SafetensorsTensor(dtype: "F32", shape: entry.latentShape, data: fill)
            obj["latent_key"] = .string(latentKey)
            if let visionShape = entry.visionShape {
                let vKey = "references.\(index).vision"
                tensors[vKey] = SafetensorsTensor(
                    dtype: "F32", shape: visionShape,
                    data: float32Bytes([Float](repeating: 0.5, count: visionShape.reduce(1, *)))
                )
                obj["vision_key"] = .string(vKey)
            }
            if entry.kind == .video {
                obj["timestamps"] = .array((entry.timestamps ?? [0.0, 0.5]).map(JSONValue.double))
                obj["frame_count"] = .int(22)
                obj["fps"] = .double(24.0)
                obj["original_resampled_frames"] = .int(22)
                obj["frame_policy"] = .string("pad final frame")
            }
        }
        return .object(obj)
    }
    let manifest: JSONValue = .object([
        "format": .string("bexplains.refpack"), "version": .int(1),
        "name": .string(name), "target": .string(target), "source_target": .string("h3_video"),
        "encoder_class": .string("minimax_h3.MiniMaxH3VideoVAE"), "entries": .array(entryObjects),
    ])
    try SafetensorsFile(
        metadata: [ReferenceAssetSafetensors.refPackMetaKey: manifest.pythonDumps()], tensors: tensors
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
    for idx in 0 ..< totalFrames {
        channel[idx] = idx < silenceFrames ? 0 : Float(0.4 * sin(2.0 * .pi * 440.0 * Double(idx) / sampleRate))
    }
    try file.write(from: buffer)
}

@Suite("Reference asset models and audit")
struct ReferenceAssetTests {
    @Test func roleDefaultsSlugAndTokenMathMatchUpstreamSpecs() {
        #expect(RefPackRole.defaultRole(for: .facialIdentity) == .character)
        #expect(RefPackRole.defaultRole(for: .fullIdentity) == .character)
        #expect(RefPackRole.defaultRole(for: .characterDesign) == .subject)
        #expect(RefPackRole.defaultRole(for: .object) == .item && RefPackRole.defaultRole(for: .style) == .style)
        #expect(RefPackRole.defaultRole(for: .motion) == .motion && RefPackRole.defaultRole(for: .custom) == .subject)
        #expect(RefPackRole.character.guidance.localizedCaseInsensitiveContains("human"))
        #expect(RefPackRole.subject.guidance.localizedCaseInsensitiveContains("dragon"))
        #expect(RefPackRole.outfit.conceptType == "clothing" && RefPackRole.audio.conceptType == "voice")
        #expect(RefPackRole.location.conceptType == "background")
        #expect(ReferenceAssetSlug.sanitize("Violet Sorrengail!") == "violet-sorrengail")
        #expect(ReferenceAssetSlug.sanitize("tairn.references") == "tairn")
        #expect(ReferenceAssetSlug.isValid("violet-sorrengail") && !ReferenceAssetSlug.isValid("scene.references"))
        let sq = ReferenceTokenCalculator.estimateStill(width: 1024, height: 1024)
        #expect(sq.refPackWidth == 832 && sq.refPackTokens == 676)
        let tiny = ReferenceTokenCalculator.estimateStill(width: 200, height: 200)
        #expect(tiny.refPackWidth == 320 && tiny.refPackTokens == 100)
        #expect(ReferenceTokenCalculator.alignRefPackVideoFrames(frameCount: 25, fps: 24, policy: .padFinalFrame) == 39)
        #expect(ReferenceTokenCalculator.alignRefPackVideoFrames(frameCount: 25, fps: 24, policy: .trimTail) == 22)
        #expect(ReferenceTokenCalculator.estimateAudioTokens(durationSeconds: 4.0) == 320)
    }

    @Test func refPackBuildUsesModelTableMegapixels() {
        // 0.7 MP matches the studio's base shot size (ComfyUI's H3 reference template matches reference
        // area to the canvas).
        let config = ConceptReferenceConfig(role: .subject)
        #expect(config.referenceMegapixels == 0.7)
    }

    @Test func faceAuditAndAudioAuditDetectAnglesSoloMatchesAndLeadingSilence() throws {
        let violet = FaceIdentityScore(trigger: "VIOLET", similarity: 0.55, band: .match)
        let xaden = FaceIdentityScore(trigger: "XADEN", similarity: 0.51, band: .match)
        let batch = FaceRecognitionBatch(
            samples: [
                "solo.png": FaceRecognitionResult(faces: [RecognizedFace(box: .zero, scores: [violet])]),
                "duo.png": FaceRecognitionResult(faces: [
                    RecognizedFace(box: .zero, scores: [violet]), RecognizedFace(box: .zero, scores: [xaden]),
                ]),
                "review.png": FaceRecognitionResult(
                    faces: [RecognizedFace(box: .zero, scores: [violet])], reviewReason: "Blurry"
                ),
            ],
            referenceWarnings: [:]
        )
        #expect(ReferenceFaceAudit.soloMatchSampleIDs(from: batch, trigger: "VIOLET") == ["solo.png"])
        let p: (Double, Double) -> CGPoint = { CGPoint(x: $0, y: $1) }
        let front = [p(40, 50), p(80, 50), p(61, 72), p(46, 92), p(74, 92)]
        let threeQuarter = [p(40, 50), p(80, 50), p(70, 72), p(48, 92), p(76, 92)]
        let profile = [p(40, 50), p(80, 50), p(78, 72), p(52, 92), p(78, 92)]
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: front) == .front)
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: threeQuarter) == .threeQuarter)
        #expect(ReferenceFaceAudit.classifyAngle(fivePoints: profile) == .profile)
        #expect(ReferenceFaceAudit.summarizeAngles([.front, .front, .front, .front]).guidanceNote != nil)
        let dir = temporaryTestDirectory("refasset-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let silentURL = dir.appendingPathComponent("delayed.wav"), crispURL = dir.appendingPathComponent("crisp.wav")
        try writeTestWAV(to: silentURL, sampleRate: 16000, leadingSilence: 0.45, toneSeconds: 1.0)
        try writeTestWAV(to: crispURL, sampleRate: 16000, leadingSilence: 0.05, toneSeconds: 1.0)
        let silentAudit = try AudioReferenceAudit.inspect(url: silentURL)
        #expect(silentAudit.hasLeadingSilenceWarning && silentAudit.leadingSilenceSeconds >= 0.40)
        #expect(silentAudit.leadingSilenceWarning?.contains("t = 0.0 s") == true)
        #expect(try !AudioReferenceAudit.inspect(url: crispURL).hasLeadingSilenceWarning)
    }

    @Test func projectAppStateRoundTripsRefPackConfig() throws {
        var state = ProjectAppState()
        let config = ConceptReferenceConfig(
            role: .subject, referenceDescription: "Obsidian dragon.", selectedMediaNames: ["tairn_01.png"]
        )
        state.referenceConfigs["TAIRN"] = config
        let decoded = try JSONDecoder().decode(ProjectAppState.self, from: JSONEncoder().encode(state))
        #expect(decoded == state)
    }

    @Test func audioRoleBuildDropsHiddenProjectImagesAndPrunesRoleMedia() async throws {
        let project = try await makeDemoProject()
        defer { try? FileManager.default.removeItem(at: project.directory) }
        let concept = try Concept(trigger: "NORA7", targetConcept: .facialIdentity)
        let audioDir = ReferenceAssetPaths.audioFolder(in: project.directory)
        try FileManager.default.createDirectory(at: audioDir, withIntermediateDirectories: true)
        let clipURL = audioDir.appendingPathComponent("nora7-voice.wav")
        try writeTestWAV(to: clipURL, sampleRate: 16000, leadingSilence: 0.02, toneSeconds: 1.0)

        var config = ConceptReferenceConfig.defaultConfig(for: concept, mediaNames: project.images.map(\.id))
        #expect(!config.selectedMediaNames.isEmpty)
        config.role = .audio
        config.voiceClipRelativePath = ".conceptstudio/reference-assets/audio/nora7-voice.wav"

        let request = try StudioSession.makeReferenceAssetBuildRequest(for: concept, config: config, in: project)
        #expect(request.visualInputs.isEmpty && request.audioInput?.fileURL.lastPathComponent == "nora7-voice.wav")
        try GPUWorkspace.validateReferenceAssetRequest(request, in: project.directory)
        #expect(ConceptReferenceConfig.compatibleMediaNames(["a.png", "b.mp4"], for: .audio).isEmpty)
        #expect(ConceptReferenceConfig.compatibleMediaNames(["a.png", "b.mp4"], for: .character) == ["a.png"])
        #expect(ConceptReferenceConfig.compatibleMediaNames(["a.png", "b.mp4"], for: .motion) == ["b.mp4"])
    }

    @Test func pathConfinementBlocksTraversalSymlinkEscapesAndDeletedArtifacts() throws {
        let root = temporaryTestDirectory("refasset-confinement")
        defer { try? FileManager.default.removeItem(at: root) }
        let projectDir = root.appendingPathComponent("project", isDirectory: true)
        let outsideDir = root.appendingPathComponent("outside", isDirectory: true)
        let audioDir = ReferenceAssetPaths.audioFolder(in: projectDir)
        let buildDir = ReferenceAssetPaths.buildFolder(slug: "violet", buildID: "b1", in: projectDir)
        let refpackDir = buildDir.appendingPathComponent("refpack", isDirectory: true)
        for folder in [audioDir, outsideDir, refpackDir] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        let secretAudio = outsideDir.appendingPathComponent("secret.m4a")
        let secretPack = outsideDir.appendingPathComponent("secret.safetensors")
        try Data("secret".utf8).write(to: secretAudio)
        try Data("pack".utf8).write(to: secretPack)
        let symlinkAudio = audioDir.appendingPathComponent("escape.m4a")
        let symlinkPack = refpackDir.appendingPathComponent("violet.safetensors")
        try FileManager.default.createSymbolicLink(at: symlinkAudio, withDestinationURL: secretAudio)
        try FileManager.default.createSymbolicLink(at: symlinkPack, withDestinationURL: secretPack)

        let traversalCfg = ConceptReferenceConfig(role: .audio, voiceClipRelativePath: "../outside/secret.m4a")
        let absoluteCfg = ConceptReferenceConfig(role: .audio, voiceClipRelativePath: secretAudio.path)
        let symlinkCfg = ConceptReferenceConfig(
            role: .audio, voiceClipRelativePath: ".conceptstudio/reference-assets/audio/escape.m4a"
        )
        #expect(traversalCfg.voiceClipURL(in: projectDir) == nil && absoluteCfg.voiceClipURL(in: projectDir) == nil)
        #expect(symlinkCfg.voiceClipURL(in: projectDir) == nil)

        let escapedAsset = BuiltReferenceAsset(
            buildID: "b1", slug: "violet", trigger: "VIOLET",
            relativeDirectory: ".conceptstudio/reference-assets/violet/b1",
            receipt: ReferenceAssetReceipt(
                slug: "violet", name: "Violet", role: .character, conceptType: "identity",
                artifacts: [
                    ReferenceAssetArtifact(kind: .refpackVisual, path: "refpack/violet.safetensors"),
                    ReferenceAssetArtifact(kind: .refpackAudio, path: "../../../../outside/secret.safetensors"),
                ]
            ),
            createdAt: Date()
        )
        #expect(escapedAsset.artifactURL(kind: .refpackVisual, in: projectDir) == nil)
        #expect(escapedAsset.artifactURL(kind: .refpackAudio, in: projectDir) == nil)
        #expect(!escapedAsset.hasAvailableRefPack(in: projectDir))
        let badReq = ReferenceAssetBuildRequest(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", config: ConceptReferenceConfig(role: .audio),
            visualInputs: [],
            audioInput: ReferenceAssetBuildInput(sampleID: "e.m4a", fileURL: symlinkAudio, kind: .audio)
        )
        #expect(throws: Error.self) { try GPUWorkspace.validateReferenceAssetRequest(badReq, in: projectDir) }
    }
}

extension ReferenceAssetTests {
    @Test func descriptionLimitMatchesWorkerCodePointsWithoutTruncation() throws {
        let text = String(repeating: "e\u{301}", count: 2000)
        var request = ReferenceAssetBuildRequest(
            slug: "test", name: "Test", config: ConceptReferenceConfig(role: .character, referenceDescription: text),
            visualInputs: [.init(sampleID: "sample", fileURL: URL(fileURLWithPath: "/sample.png"), kind: .image)],
            audioInput: nil
        )
        try GPUWorkspace.validateReferenceAssetRequest(request)
        #expect(GPUWorkspace.stagedReferenceInputs(request).manifest.description == text)
        for invalid in [text + "x", "embedded\0null"] {
            request.config.referenceDescription = invalid
            #expect(throws: StudioError.self) { try GPUWorkspace.validateReferenceAssetRequest(request) }
        }
    }

    @Test func wireContractManifestAndCanonicalReceiptMatchPodagentSchema() throws {
        let manifest = ReferenceAssetManifest(
            slug: "violet-sorrengail", name: "Violet Sorrengail", trigger: "VIOLET",
            role: .character, conceptType: "identity", description: "Silver-tipped dark hair.",
            referenceMegapixels: 0.3, videoFramePolicy: .padFinalFrame,
            sources: [
                ReferenceAssetManifestSource(
                    filename: "s0001.png", kind: .image, originalName: "v1.png"
                ),
                ReferenceAssetManifestSource(filename: "a0001.wav", kind: .audio, originalName: "v.wav"),
            ]
        )
        let encoded = try JSONValue(parsing: JSONEncoder().encode(manifest)).objectValue
        #expect(encoded?["schema_version"]?.intValue == 1 && encoded?["concept_type"]?.stringValue == "identity")
        #expect(encoded?["video_frame_policy"]?.stringValue == "pad final frame")
        #expect(encoded?["formats"] == nil)
        #expect(encoded?["sources"]?.arrayValue?.first?.objectValue?["mask_filename"] == nil)

        let receiptJSON = Data("""
        {"schema_version":1,"slug":"violet-sorrengail","name":"Violet Sorrengail","trigger":"VIOLET",
         "role":"character","concept_type":"identity","description":"Silver-tipped dark hair.",
         "model_family":"minimax-h3","vae_source_repo":"Comfy-Org/MiniMax-H3","vae_source_revision":"e5eb",
         "video_vae_file":"vae/v.safetensors","audio_vae_file":"vae/a.safetensors","reference_megapixels":0.3,
         "visual_tokens_refpack":289,"audio_tokens":320,"preview_path":"preview.png",
         "sources":[],"created_at":"2026-11-30T21:15:00Z","artifacts":[
          {"kind":"refpack_visual","path":"refpack/violet-sorrengail.safetensors","format":"bexplains.refpack",
           "format_version":1,"target":"h3","entry_count":1,"entry_kinds":["image"],"tokens":289,
           "size_bytes":123456,"sha256":"aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa"},
          {"kind":"refpack_audio","path":"refpack/violet-sorrengail-audio.safetensors","format":"bexplains.refpack",
           "format_version":1,"target":"h3_video","entry_count":1,"entry_kinds":["audio"],
           "tokens":320,"size_bytes":98765,
           "sha256":"bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb"}]}
        """.utf8)
        let receipt = try JSONDecoder().decode(ReferenceAssetReceipt.self, from: receiptJSON)
        #expect(receipt.slug == "violet-sorrengail" && receipt.artifacts.count == 2)
        #expect(receipt.artifacts[0].sizeBytes == 123_456 && receipt.artifacts[1].entryKinds == [.audio])
    }

    @Test func nativeVisionRowsMatchTheEncoderGrid() {
        let rows = ReferenceAssetSafetensors.imageVisionRows(forVisionShape:)
        #expect(rows([1, 640, 1120, 3]) == 700)
        #expect(rows([1, 2048, 2048, 3]) == 4096)
        #expect(rows([1, 80, 112, 3]) == 8) // Half a grid unit rounds to even on both axes.
        #expect(rows([1, 32, 32, 3]) == 4)
        #expect(rows([1, 4096, 4096, 3]) == 12544)
        #expect(rows([1, 0, 32, 3]) == nil)
        #expect(rows([2, 64, 64, 3]) == nil)
    }

    @Test func nativePreviewCountsVisionSeparatelyFromLatentsAfterDeduplication() throws {
        let dir = temporaryTestDirectory("refasset-vision-rows")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let input = SceneBundleEntryInput(fileURL: dir.appendingPathComponent("still.safetensors"), role: .subject)
        let frame = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 96, 128, 3])
        try writeRefPackFixture(to: input.fileURL, name: "still", target: "h3", entries: [frame, frame])
        let map = try ReferenceAssetSafetensors.previewSceneMap(entries: [input, input], bundleName: "shot")
        #expect(map.deduplicatedCount == 1)
        #expect(map.totalTokens == 8)
        #expect(map.imageVisionRows == 24)
        let restored = try JSONDecoder().decode(SceneReferenceMap.self, from: JSONEncoder().encode(map))
        #expect(restored.imageVisionRows == nil)
        #expect(restored.totalTokens == map.totalTokens)
    }

    @Test func safetensorsSceneBundlerDeduplicatesAssignsSubjectIDsAndWritesValidContainer() throws {
        let dir = temporaryTestDirectory("refasset-bundler")
        defer { try? FileManager.default.removeItem(at: dir) }

        let (entries, bundleURL, map) = try makeSceneBundleFixture(in: dir)
        let mapURL = dir.appendingPathComponent("parapet-scene.reference-map.json")
        #expect(map.deduplicatedCount == 1 && map.target == "h3_video" && map.hasAudioRef && map.audioTokens == 320)
        let violetG = try #require(map.groups.first { $0.name == "violet" })
        let tairnG = try #require(map.groups.first { $0.name == "tairn" })
        let daggerG = try #require(map.groups.first { $0.name == "dagger" })
        #expect(violetG.roleID == 1 && violetG.subjectID == 1 && violetG.mediaTags == ["<Picture 1>", "<Picture 2>"])
        #expect(tairnG.roleID == 2 && tairnG.subjectID == 2 && tairnG.mediaTags == ["<Picture 3>"])
        #expect(daggerG.roleID == 1 && daggerG.subjectID == 3 && daggerG.mediaTags == ["<Picture 4>"])
        #expect(map.groups.first { $0.name == "flight" }?.mediaTags == ["<Video 1>"])
        #expect(map.groups.first { $0.name == "violet-audio" }?.mediaTags == ["<Audio 1>"])

        let reopened = try SafetensorsFile.read(from: bundleURL)
        let rawMeta = try #require(reopened.metadata["bexplains_references"])
        let metaObj = try #require(JSONValue(parsing: rawMeta).objectValue)
        #expect(metaObj["format"]?.stringValue == "bexplains.references" && metaObj["version"]?.intValue == 1)
        #expect(try JSONDecoder().decode(SceneReferenceMap.self, from: Data(contentsOf: mapURL)) == map)
        try verifyWorkerAssembly(entries, bundleURL: bundleURL)
    }

    private func makeSceneBundleFixture(in dir: URL) throws
        -> (entries: [SceneBundleEntryInput], bundleURL: URL, map: SceneReferenceMap) {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let violetURL = dir.appendingPathComponent("violet.safetensors")
        let tairnURL = dir.appendingPathComponent("tairn.safetensors")
        let daggerURL = dir.appendingPathComponent("dagger.safetensors")
        let flightURL = dir.appendingPathComponent("flight.safetensors")
        let audioURL = dir.appendingPathComponent("violet-audio.safetensors")
        let img4 = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 64, 64, 3])
        let img6 = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 6], visionShape: [1, 64, 96, 3])
        let img2 = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 2, 2], visionShape: [1, 32, 32, 3])
        let vid = TestRefPackEntry(kind: .video, latentShape: [1, 24, 7, 4, 4], visionShape: [2, 64, 64, 3])
        let aud = TestRefPackEntry(kind: .audio, latentShape: [1, 32, 2, 160])
        try writeRefPackFixture(to: violetURL, name: "violet", target: "h3", entries: [img4, img6])
        try writeRefPackFixture(to: tairnURL, name: "tairn", target: "h3", entries: [img4])
        try writeRefPackFixture(to: daggerURL, name: "dagger", target: "h3", entries: [img2])
        try writeRefPackFixture(to: flightURL, name: "flight", target: "h3_video", entries: [vid])
        try writeRefPackFixture(to: audioURL, name: "violet-audio", target: "h3_video", entries: [aud])

        let bundleURL = dir.appendingPathComponent("parapet-scene.references.safetensors")
        let mapURL = dir.appendingPathComponent("parapet-scene.reference-map.json")
        let entries = [
            SceneBundleEntryInput(fileURL: violetURL, role: .character, description: "Violet"),
            SceneBundleEntryInput(fileURL: violetURL, role: .character, description: "Dup Violet"),
            SceneBundleEntryInput(fileURL: tairnURL, role: .subject, description: "Dragon"),
            SceneBundleEntryInput(fileURL: daggerURL, role: .item, description: "Dagger"),
            SceneBundleEntryInput(fileURL: flightURL, role: .motion, description: "Flight"),
            SceneBundleEntryInput(fileURL: audioURL, role: .audio, description: "Voice"),
        ]
        var tooLong = entries[0]
        tooLong.description = String(repeating: "x", count: 4001)
        #expect(throws: StudioError.self) {
            try ReferenceAssetSafetensors.previewSceneMap(entries: [tooLong], bundleName: "oversize")
        }
        let map = try ReferenceAssetSafetensors.assembleSceneBundle(
            entries: entries,
            outputURL: bundleURL,
            writeMapURL: mapURL
        )
        return (entries, bundleURL, map)
    }

    /// Needs the upstream ComfyUI RefPacks checkouts and `uv`:
    /// CONCEPTSTUDIO_REFPACKS_UPSTREAM_DIR=<dir> swift test --package-path app --filter upstreamPythonRefPacks
    @Test(.enabled(if: upstreamRefPacksDirectory != nil, "CONCEPTSTUDIO_REFPACKS_UPSTREAM_DIR is not set"))
    func upstreamPythonRefPacksReadTheAppBundle() throws {
        let dir = temporaryTestDirectory("refasset-bundler-upstream")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fixture = try makeSceneBundleFixture(in: dir)
        try verifyUpstreamPythonRefPacksRoundTrip(bundleURL: fixture.bundleURL, expectedReport: fixture.map.reportLines)
    }

    private func verifyUpstreamPythonRefPacksRoundTrip(bundleURL: URL, expectedReport: [String]) throws {
        let upstream = try #require(upstreamRefPacksDirectory)
        let script = """
        import importlib.util, json, sys, types
        up, bundle = sys.argv[1], sys.argv[2]
        def load_pkg(name, path, subs):
            pkg = types.ModuleType(name); pkg.__path__ = [path]; sys.modules[name] = pkg; out = {}
            for s in subs:
                full = f"{name}.{s}"
                spec = importlib.util.spec_from_file_location(full, f"{path}/{s}.py")
                mod = importlib.util.module_from_spec(spec); sys.modules[full] = mod; spec.loader.exec_module(mod)
                setattr(pkg, s, mod); out[s] = mod
            return out
        rp = load_pkg("bexplains_refpacks", up + "/ComfyUI-RefPacks", ("core", "storage"))
        h3 = load_pkg("_upstream_h3_refpacks", up + "/ComfyUI-MiniMax-H3-RefPacks", ("core",))["core"]
        refs = rp["storage"].load_references(bundle)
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
        (proc.standardOutput, proc.standardError) = (out, err)
        try proc.run()
        proc.waitUntilExit()
        let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        #expect(proc.terminationStatus == 0, "Python RefPacks round-trip failed: \(stderr)")
        #expect(try JSONDecoder().decode([String].self, from: out.fileHandleForReading.readDataToEndOfFile())
            == expectedReport)
    }

    @Test func safetensorsSceneBundlerEnforcesRoleMediaAndConfinedBundleInputs() throws {
        let dir = temporaryTestDirectory("refasset-bundler-rules")
        defer { try? FileManager.default.removeItem(at: dir) }
        let refpackDir = dir.appendingPathComponent("assets/violet/b1/refpack", isDirectory: true)
        try FileManager.default.createDirectory(at: refpackDir, withIntermediateDirectories: true)

        let stillURL = refpackDir.appendingPathComponent("violet.safetensors")
        let audioPackURL = refpackDir.appendingPathComponent("violet-audio.safetensors")
        let videoURL = dir.appendingPathComponent("flight.safetensors")
        let img = TestRefPackEntry(kind: .image, latentShape: [1, 24, 1, 4, 4], visionShape: [1, 64, 64, 3])
        let aud = TestRefPackEntry(kind: .audio, latentShape: [1, 32, 2, 80])
        let vid = TestRefPackEntry(kind: .video, latentShape: [1, 24, 7, 4, 4], visionShape: [2, 64, 64, 3])
        try writeRefPackFixture(to: stillURL, name: "violet", target: "h3", entries: [img])
        try writeRefPackFixture(to: audioPackURL, name: "violet-audio", target: "h3_video", entries: [aud])
        try writeRefPackFixture(to: videoURL, name: "flight", target: "h3_video", entries: [vid])

        let silentMap = try ReferenceAssetSafetensors.assembleSceneBundle(
            entries: [SceneBundleEntryInput(fileURL: stillURL, role: .subject)],
            outputURL: dir.appendingPathComponent("silent.references.safetensors")
        )
        #expect(!silentMap.hasAudioRef && silentMap.allowRawPromptWarning?.contains("Allow Raw Prompt") == true)
        let headerPreview = try ReferenceAssetSafetensors.previewSceneMap(
            entries: [
                SceneBundleEntryInput(fileURL: stillURL, role: .subject),
                SceneBundleEntryInput(fileURL: stillURL, role: .subject),
            ],
            bundleName: "silent"
        )
        #expect(headerPreview.groups == silentMap.groups && headerPreview.deduplicatedCount == 1)
        #expect(headerPreview.visualTokens == silentMap.visualTokens && headerPreview.target == silentMap.target)

        let built = ReferenceAssetRecord(
            receipt: ShotsMedia.ReferenceAssetReceipt(
                slug: "violet", name: "Violet", role: .character, conceptType: "identity",
                artifacts: [
                    ShotsMedia.ReferenceAssetArtifact(kind: .refpackVisual, path: "refpack/violet.safetensors"),
                    ShotsMedia.ReferenceAssetArtifact(kind: .refpackAudio, path: "refpack/violet-audio.safetensors"),
                ]
            ),
            buildDirectory: refpackDir.deletingLastPathComponent()
        )
        #expect(ReferenceAssetSafetensors.bundleInputs(for: [built]).map(\.role) == [.character, .audio])
        try FileManager.default.removeItem(at: audioPackURL)
        #expect(ReferenceAssetSafetensors.bundleInputs(for: [built]).map(\.role) == [.character])
        #expect(throws: Error.self) {
            _ = try ReferenceAssetSafetensors.assembleSceneBundle(
                entries: [SceneBundleEntryInput(fileURL: videoURL, role: .character)],
                outputURL: dir.appendingPathComponent("bad.references.safetensors")
            )
        }
        #expect(throws: Error.self) { _ = try SafetensorsFile.read(from: Data([1, 2, 3])) }
    }

    @MainActor @Test func cloudBuildUploadsDownloadsAndStopsPodOnCancellation() async throws {
        let (preferences, suite) = try temporaryPreferences()
        defer { preferences.removePersistentDomain(forName: suite) }
        let session = makeTestSession(preferences: preferences)
        let transport = try await connectComputePod(to: session)
        let workspace = session.gpu
        let guardAgent = try #require(workspace.agent)
        session.project = try await makeDemoProject()
        let project = try #require(session.project)
        defer { session.stopImageAnalysis(); try? FileManager.default.removeItem(at: project.directory) }

        let image = try #require(project.images.first)
        let audioURL = project.directory.appendingPathComponent("voice.wav")
        try Data("wav".utf8).write(to: audioURL)
        let receipt = ReferenceAssetReceipt(
            slug: "violet", name: "VIOLET", trigger: "VIOLET", role: .character, conceptType: "identity",
            visualTokensRefPack: 289, audioTokens: 160,
            artifacts: [ReferenceAssetArtifact(
                kind: ReferenceAssetArtifact.Kind.refpackVisual, path: "refpack/violet.safetensors",
                format: "bexplains.refpack", target: "h3", entryCount: 1, entryKinds: [.image],
                tokens: 289, sizeBytes: 7, sha256: sha256(Data("refpack".utf8))
            )],
            createdAt: "2026-11-30T21:15:00Z"
        )
        let receiptData = try JSONEncoder().encode(receipt)
        let agent = FakeReferenceAssetAgent(
            outputs: [
                "receipt.json": receiptData,
                "preview.png": Data("preview".utf8),
                "refpack/violet.safetensors": Data("refpack".utf8),
            ],
            logText: "[refasset] encoded 1/2 s0001.png (image)\n[refasset] complete violet"
        )
        await agent.useGuard(guardAgent)
        workspace.agent = agent
        workspace.updateServiceState([AgentService(
            name: "build-reference-asset", state: "idle", groupAlive: false, available: true, supportsHFToken: true
        )])
        let request = ReferenceAssetBuildRequest(
            slug: "violet", name: "VIOLET", trigger: "VIOLET",
            config: ConceptReferenceConfig(role: .character, selectedMediaNames: [image.id]),
            visualInputs: [ReferenceAssetBuildInput(sampleID: image.id, fileURL: image.url, kind: .image)],
            audioInput: ReferenceAssetBuildInput(sampleID: "voice.wav", fileURL: audioURL, kind: .audio)
        )
        let outcome = try await workspace.buildReferenceAsset(request, in: project.directory) { _ in }
        #expect(await agent.uploads.map(\.name).last == "manifest.json" && !workspace.isBusy)
        #expect(FileManager.default.fileExists(
            atPath: outcome.outputDirectory.appendingPathComponent("refpack/violet.safetensors").path
        ))
        #expect(session.compute.jobs.records.last?.state == .done)
        #expect(session.compute.jobs.records.last?.remoteID == outcome.buildID)
        try await checkReassignedReferenceAgent(
            request, in: project.directory, matching: workspace, transport: transport, preferences: preferences
        )
        let slowAgent = FakeReferenceAssetAgent(outputs: [:], logText: "[refasset] starting violet", stayRunning: true)
        await slowAgent.useGuard(guardAgent)
        workspace.agent = slowAgent
        let concept = try Concept(trigger: "VIOLET", targetConcept: .facialIdentity)
        var cancelledFlag = false
        let cfg = ConceptReferenceConfig(
            role: .character, referenceDescription: "Character reference for Violet.",
            descriptionAuthoredByCaptioner: true, selectedMediaNames: [image.id]
        )
        let maybeTask = session.buildReferenceAsset(
            for: concept, config: cfg, onProgress: { _ in },
            onSuccess: { _ in Issue.record("Unexpected success") },
            onFailure: { Issue.record("Unexpected failure: \($0)") },
            onCancelled: { cancelledFlag = true }
        )
        let task = try #require(maybeTask)
        try await waitUntil {
            [.submitted, .running].contains(session.compute.jobs.records.last?.state) || !session.busy
        }
        try #require(await slowAgent.starts.contains { $0.service == "build-reference-asset" })
        task.cancel()
        await task.value
        #expect(await slowAgent.stops == ["build-reference-asset"] && cancelledFlag && !workspace.isBusy)
    }

    @MainActor private func checkReassignedReferenceAgent(
        _ request: ReferenceAssetBuildRequest, in folder: URL, matching workspace: GPUWorkspace,
        transport: any HTTPTransport, preferences: UserDefaults
    ) async throws {
        // A restarted or reassigned service cannot certify the old build. A cancelled start
        // response may still have started our run; stop it only while it is still ours.
        // These independent service-level failures intentionally have no rental owner.
        let isolated = makeWorkspace(transport, preferences)
        isolated.pod = workspace.pod
        let replaced = FakeReferenceAssetAgent(outputs: [:], logText: "", reportedRun: "different-run")
        isolated.agent = replaced
        do {
            _ = try await isolated.buildReferenceAsset(request, in: folder) { _ in }
            Issue.record("A different run completed this build")
        } catch {
            #expect(error.localizedDescription.contains("no longer reports"))
        }
        for reportedRun in [nil, "different-run"] as [String?] {
            let lostReply = FakeReferenceAssetAgent(
                outputs: [:], logText: "", stayRunning: true, reportedRun: reportedRun, cancelStartReply: true
            )
            isolated.agent = lostReply
            await #expect(throws: CancellationError.self) {
                _ = try await isolated.buildReferenceAsset(request, in: folder) { _ in }
            }
            #expect(await lostReply.stops == (reportedRun == nil ? ["build-reference-asset"] : []))
        }
    }

    @Test func podAgentClientSurfacesWatchdog409OnBuildReferenceAsset() async throws {
        let client = try PodAgentClient(
            baseURL: #require(URL(string: "https://pod.example.invalid")),
            token: "tok", transport: WatchdogBlockedTransport()
        )
        do {
            try await client.start("build-reference-asset", gpus: [0], params: ["run_id": .string("r1")])
            Issue.record("Expected 409 watchdog_triggered error")
        } catch {
            #expect(error.localizedDescription.localizedCaseInsensitiveContains("watchdog"))
        }
    }
}
