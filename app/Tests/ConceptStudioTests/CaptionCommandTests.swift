import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import Testing

@Suite("Native caption CLI and private Hub write-back")
struct CaptionCommandTests {
    @Test func validateAndShowPromptRespectDraftsSkillOverridesAndVideoContext() async throws {
        let root = temporaryTestDirectory("caption-cli-validate")
        defer { try? FileManager.default.removeItem(at: root) }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let jobURL = root.appendingPathComponent("job.yaml")

        // 1. Draft job with zero concepts validates cleanly, while show-prompt and run refuse it.
        let draftYAML = """
        profile: ltx-video
        concepts: []
        samples: {}
        """
        try Data(draftYAML.utf8).write(to: jobURL)
        let draftOutput = try await CaptionCommand.run(["validate", jobURL.path], runtime: offlineRuntime())
        let draftJSON = try parseObject(draftOutput)
        #expect(draftJSON["valid"] == .bool(true))
        #expect(draftJSON["isDraft"] == .bool(true))
        #expect(draftJSON["profile"] == .string("ltx-video"))
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(["show-prompt", jobURL.path, "0001.mp4"], runtime: offlineRuntime())
        }

        // 2. Populated job validates, inspects captioner & critic prompts for still/video, rejects unmapped samples.
        let populatedURL = try writeSampleJob(at: root, profile: "ltx-image")
        let validOutput = try await CaptionCommand.run(["validate", populatedURL.path], runtime: offlineRuntime())
        let validJSON = try parseObject(validOutput)
        #expect(validJSON["valid"] == .bool(true))
        #expect(validJSON["isDraft"] == .bool(false))
        #expect(validJSON["mappedCount"] == .int(2))
        #expect(validJSON["unmappedCount"] == .int(1))

        let captionerPrompt = try await CaptionCommand.run(
            ["show-prompt", populatedURL.path, "a.png"], runtime: offlineRuntime()
        )
        #expect(captionerPrompt.contains("NORA7") && captionerPrompt.contains("The woman on the left."))
        #expect(captionerPrompt.contains("RESPONSE") && !captionerPrompt.contains("REVIEW TASK"))

        let criticPrompt = try await CaptionCommand.run(
            ["show-prompt", populatedURL.path, "clip.mp4", "--critic", "--profile", "ltx-video"],
            runtime: offlineRuntime()
        )
        #expect(criticPrompt.contains("REVIEW TASK") && criticPrompt.contains("attached_target_video"))
        #expect(criticPrompt.contains("NORA7"))

        // Unmapped sample is refused before building a prompt.
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["show-prompt", populatedURL.path, "unmapped.png"],
                runtime: offlineRuntime()
            )
        }
        // Invalid profile or invalid openai base_url is refused by validate.
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["validate", populatedURL.path, "--profile", "no-such-profile"], runtime: offlineRuntime()
            )
        }
    }

    @Test func localDryRunAndRunWriteSidecarsSummaryProtectHumanFinalAndSupportCriticAndOnly() async throws {
        let root = temporaryTestDirectory("caption-cli-local")
        defer { try? FileManager.default.removeItem(at: root) }
        let images = root.appendingPathComponent("images", isDirectory: true)
        let out = root.appendingPathComponent("out", isDirectory: true)
        try FileManager.default.createDirectory(at: images, withIntermediateDirectories: true)
        for name in ["a.png", "b.png", "unmapped.png"] {
            try makePNGBytes().write(to: images.appendingPathComponent(name))
        }
        let jobURL = try writeSampleJob(at: root, profile: "ltx-image", samples: [
            "a.png": ["NORA7": "The woman standing by the door."],
            "b.png": ["NORA7": "The woman seated near the window."],
            "unmapped.png": nil,
        ])

        // 1. Dry-run lists counts and unmapped sample IDs with zero model calls.
        let model = ScriptedCaptionModel(replies: [])
        let dryOutput = try await CaptionCommand.run(
            ["run", jobURL.path, "--images", images.path, "--out", out.path, "--dry-run"],
            runtime: offlineRuntime(model: model)
        )
        let dryJSON = try parseObject(dryOutput)
        #expect(dryJSON["dryRun"] == .bool(true))
        #expect(dryJSON["sourceCount"] == .int(3))
        #expect(dryJSON["mappedCount"] == .int(2))
        #expect(dryJSON["needsMapping"] == .array([.string("unmapped.png")]))
        #expect(await model.callCount == 0)

        // 2. Seed a human-final caption on b.png; run --overwrite must still protect it!
        try FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
        let humanSink = try SidecarSink(directory: out)
        let humanRecord = ResponseRecord(
            sampleID: "b.png", status: .written, source: "human", skill: "diffusion-training-captioner",
            profile: "ltx-image", captioner: ModelNames(requested: "human"), critic: nil
        )
        try await humanSink.write("b.png", caption: "Hand-edited NORA7 caption.", record: humanRecord)

        // 3. Captioner draft gets rejected once by critic, then revised & approved; writes sidecars + _summary.json.
        let captioner = ScriptedCaptionModel(replies: [
            #"{"usable": true, "caption": "NORA7 stands near the doorway in daylight.", "note": ""}"#,
            #"{"usable": true, "caption": "NORA7 stands beside a painted doorway in soft daylight.", "note": ""}"#,
        ])
        let critic = ScriptedCaptionModel(replies: [
            #"{"approved": false, "notes": ["Mention the doorway detail."]}"#,
            #"{"approved": true, "notes": []}"#,
        ])
        let runOutput = try await CaptionCommand.run(
            [
                "run", jobURL.path, "--images", images.path, "--out", out.path,
                "--overwrite", "--endpoint", "google:fake-captioner", "--critic-endpoint", "google:fake-critic",
            ],
            runtime: offlineRuntime(model: captioner, critic: critic)
        )
        let runJSON = try parseObject(runOutput)
        #expect(runJSON["counts"]?.objectValue?["written"] == .int(1))
        #expect(runJSON["counts"]?.objectValue?["skipped"] == .int(1))
        #expect(runJSON["counts"]?.objectValue?["needs_mapping"] == .int(1))
        #expect(try String(contentsOf: out.appendingPathComponent("a.txt"), encoding: .utf8)
            == "NORA7 stands beside a painted doorway in soft daylight.")
        #expect(try String(contentsOf: out.appendingPathComponent("b.txt"), encoding: .utf8)
            == "Hand-edited NORA7 caption.")
        let summaryURL = out.appendingPathComponent("_summary.json")
        #expect(FileManager.default.fileExists(atPath: summaryURL.path))
        let savedSummary = try JSONValue(parsing: Data(contentsOf: summaryURL)).objectValue
        #expect(savedSummary?["counts"]?.objectValue?["written"] == .int(1))

        // 4. --only restricts work to selected sample IDs only.
        let onlyModel = ScriptedCaptionModel(replies: [
            #"{"usable": true, "caption": "NORA7 stands in warm afternoon light.", "note": ""}"#,
        ])
        let onlyOutput = try await CaptionCommand.run(
            [
                "run", jobURL.path, "--images", images.path, "--out", out.path,
                "--only", "a.png", "--overwrite", "--endpoint", "google:fake-captioner",
            ],
            runtime: offlineRuntime(model: onlyModel)
        )
        let onlyJSON = try parseObject(onlyOutput)
        #expect(onlyJSON["counts"]?.objectValue?["written"] == .int(1))
        #expect(onlyJSON["outcomes"]?.arrayValue?.count == 1)
        #expect(await onlyModel.callCount == 1)
    }

    @Test func hubCaptionRunWriteBackNoPushAndPublicRepoRefusalUseHubFolderSink() async throws {
        let root = temporaryTestDirectory("caption-cli-hub-writeback")
        defer { try? FileManager.default.removeItem(at: root) }
        let jobURL = try writeSampleJob(at: root, profile: "ltx-image", samples: [
            "a.png": ["NORA7": "The only person in the frame."],
            "b.png": ["NORA7": "The woman near the window."],
        ])
        let pngBytes = try makePNGBytes()
        let existingRow = MetadataRow(
            fileName: "a.png",
            caption: "Existing NORA7 portrait.",
            record: ResponseRecord(
                sampleID: "a.png", status: .written, source: "human", skill: "diffusion-training-captioner",
                profile: "ltx-image", captioner: ModelNames(requested: "human"), critic: nil
            )
        )
        let metadataBytes = ImageFolderMetadata.serialize([existingRow])

        // 1. Private Hub write-back via `caption run --repo owner/ds` commits ONLY metadata.jsonl!
        let privateHub = MockHubTransport(
            isPrivate: true,
            files: ["a.png": pngBytes, "b.png": pngBytes, "metadata.jsonl": metadataBytes]
        )
        let model = ScriptedCaptionModel(replies: [
            #"{"usable": true, "caption": "NORA7 sits beside a sunny window.", "note": ""}"#,
        ])
        let output = try await CaptionCommand.run(
            ["run", jobURL.path, "--repo", "artist/private-set", "--endpoint", "google:fake-captioner"],
            runtime: offlineRuntime(
                environment: ["HF_TOKEN": "hf_test_token"],
                hubTransport: privateHub,
                model: model
            )
        )
        let json = try parseObject(output)
        #expect(json["counts"]?.objectValue?["written"] == .int(1))
        #expect(json["counts"]?.objectValue?["skipped"] == .int(1))
        #expect(json["sink"]?.objectValue?["pushed"] == .bool(true))
        #expect(json["sink"]?.objectValue?["rows"] == .int(2))
        let committedPaths = await privateHub.committedPaths
        #expect(committedPaths == ["metadata.jsonl"])

        // 2. --no-push makes zero commit or preupload HTTP writes.
        let noPushHub = MockHubTransport(
            isPrivate: true,
            files: ["a.png": pngBytes, "b.png": pngBytes, "metadata.jsonl": metadataBytes]
        )
        let noPushModel = ScriptedCaptionModel(replies: [
            #"{"usable": true, "caption": "NORA7 sits beside a sunny window.", "note": ""}"#,
        ])
        let noPushOut = try await CaptionCommand.run(
            ["run", jobURL.path, "--repo", "artist/private-set", "--no-push", "--endpoint", "google:fake-captioner"],
            runtime: offlineRuntime(hubTransport: noPushHub, model: noPushModel)
        )
        let noPushJSON = try parseObject(noPushOut)
        #expect(noPushJSON["sink"]?.objectValue?["pushed"] == .bool(false))
        #expect(await noPushHub.committedPaths.isEmpty)

        // 3. Public destination is refused BEFORE committing metadata.jsonl.
        let publicHub = MockHubTransport(
            isPrivate: false,
            files: ["a.png": pngBytes, "b.png": pngBytes, "metadata.jsonl": metadataBytes]
        )
        let publicModel = ScriptedCaptionModel(replies: [
            #"{"usable": true, "caption": "NORA7 sits beside a sunny window.", "note": ""}"#,
        ])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["run", jobURL.path, "--repo", "artist/public-set", "--endpoint", "google:fake-captioner"],
                runtime: offlineRuntime(
                    environment: ["HF_TOKEN": "hf_test_token"],
                    hubTransport: publicHub,
                    model: publicModel
                )
            )
        }
        #expect(await publicHub.committedPaths.isEmpty)
    }

    @Test func hfPullAndWriteBackProtectHumanFinalAndRefuseTraversal() async throws {
        let root = temporaryTestDirectory("caption-cli-hf-pull")
        defer { try? FileManager.default.removeItem(at: root) }
        let pngBytes = try makePNGBytes()
        let remoteRow = MetadataRow(
            fileName: "a.png",
            caption: "Remote model caption for NORA7.",
            record: ResponseRecord(
                sampleID: "a.png", status: .written, source: "model", skill: "diffusion-training-captioner",
                profile: "ltx-image", captioner: ModelNames(requested: "gemini"), critic: nil
            )
        )
        let hub = MockHubTransport(
            isPrivate: true,
            files: ["a.png": pngBytes, "metadata.jsonl": ImageFolderMetadata.serialize([remoteRow])]
        )
        let runtime = offlineRuntime(environment: ["HF_TOKEN": "hf_test_token"], hubTransport: hub)

        // 1. hf pull downloads media + sidecars, and protects pre-existing local human-final sidecars.
        let pullDir = root.appendingPathComponent("pulled", isDirectory: true)
        let pullOut = try await CaptionCommand.run(
            ["hf", "pull", "--repo", "artist/private-set", "--to", pullDir.path], runtime: runtime
        )
        let pullJSON = try parseObject(pullOut)
        #expect(pullJSON["downloadedMedia"] == .array([.string("a.png")]))
        #expect(pullJSON["writtenSidecars"] == .array([.string("a.png")]))
        #expect(try String(contentsOf: pullDir.appendingPathComponent("a.txt"), encoding: .utf8)
            == "Remote model caption for NORA7.")

        let humanSink = try SidecarSink(directory: pullDir)
        try await humanSink.write(
            "a.png",
            caption: "Human-final NORA7 edit.",
            record: ResponseRecord(
                sampleID: "a.png", status: .written, source: "human", skill: "diffusion-training-captioner",
                profile: "ltx-image", captioner: ModelNames(requested: "human"), critic: nil
            )
        )
        let secondPull = try await CaptionCommand.run(
            ["hf", "pull", "--repo", "artist/private-set", "--to", pullDir.path, "--overwrite"], runtime: runtime
        )
        let secondPullJSON = try parseObject(secondPull)
        #expect(secondPullJSON["skippedHumanFinal"] == .array([.string("a.png")]))
        #expect(try String(contentsOf: pullDir.appendingPathComponent("a.txt"), encoding: .utf8)
            == "Human-final NORA7 edit.")

        // 2. hf write-back writes the local human-final sidecar back to metadata.jsonl on the private repo.
        let wbOut = try await CaptionCommand.run(
            ["hf", "write-back", "--images", pullDir.path, "--repo", "artist/private-set"], runtime: runtime
        )
        let wbJSON = try parseObject(wbOut)
        #expect(wbJSON["pushed"] == .bool(true) && wbJSON["captions"] == .int(1))
        let latestMeta = try #require(await hub.committedFileBytes["metadata.jsonl"])
        let parsedRows = try ImageFolderMetadata.parse(latestMeta)
        #expect(parsedRows.first?.caption == "Human-final NORA7 edit.")
        #expect(parsedRows.first?.record?.isHumanFinal == true)

        // 3. Path traversal entry in remote dataset is refused during hf pull.
        let evilHub = MockHubTransport(isPrivate: true, files: ["../escape.png": pngBytes])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["hf", "pull", "--repo", "artist/evil", "--to", pullDir.path],
                runtime: offlineRuntime(hubTransport: evilHub)
            )
        }
    }

    @Test func hfPushJobAndFetchJobVerifyPrivateRepoAndValidYAML() async throws {
        let root = temporaryTestDirectory("caption-cli-hf-job")
        defer { try? FileManager.default.removeItem(at: root) }
        let jobURL = try writeSampleJob(at: root, profile: "ltx-image")
        let hub = MockHubTransport(isPrivate: true, files: [:])
        let runtime = offlineRuntime(environment: ["HF_TOKEN": "hf_test_token"], hubTransport: hub)

        // 1. hf push-job uploads validated job.yaml to private repo.
        let pushOut = try await CaptionCommand.run(
            ["hf", "push-job", jobURL.path, "--repo", "artist/private-set"], runtime: runtime
        )
        let pushJSON = try parseObject(pushOut)
        #expect(pushJSON["path"] == .string("concept-captioner/job.yaml"))
        #expect(await hub.committedPaths.contains("concept-captioner/job.yaml"))

        // 2. hf push-job refuses public repositories before uploading.
        let publicHub = MockHubTransport(isPrivate: false, files: [:])
        await #expect(throws: (any Error).self) {
            _ = try await CaptionCommand.run(
                ["hf", "push-job", jobURL.path, "--repo", "artist/public-set"],
                runtime: offlineRuntime(environment: ["HF_TOKEN": "hf_test_token"], hubTransport: publicHub)
            )
        }
        #expect(await publicHub.committedPaths.isEmpty)

        // 3. hf fetch-job downloads and validates concept-captioner/job.yaml atomically.
        let fetchedURL = root.appendingPathComponent("fetched-job.yaml")
        let fetchOut = try await CaptionCommand.run(
            ["hf", "fetch-job", "--repo", "artist/private-set", "--to", fetchedURL.path], runtime: runtime
        )
        let fetchJSON = try parseObject(fetchOut)
        #expect(fetchJSON["destination"] == .string(fetchedURL.path))
        let reloaded = try Job.load(contentsOf: fetchedURL)
        #expect(reloaded.triggers == ["NORA7"])
    }

    @Test func environmentKeyStorePinsVLLMKeyToConfiguredOrigin() throws {
        let store = EnvironmentKeyStore(environment: [
            "VLLM_BASE_URL": "http://127.0.0.1:8000/v1",
            "VLLM_API_KEY": "secret-vllm",
            "GOOGLE_API_KEY": "secret-google",
        ])
        #expect(try store.apiKey(for: .google) == "secret-google")
        #expect(try store.apiKey(for: .vllm) == "secret-vllm")
        #expect(try Endpoints.vllmCredentialMatchesTarget(
            targetURL: "http://127.0.0.1:8000/v1", configuredBaseURL: store.vllmBaseURL
        ))
        #expect(try !Endpoints.vllmCredentialMatchesTarget(
            targetURL: "http://127.0.0.1:9000/v1", configuredBaseURL: store.vllmBaseURL
        ))
    }

    // MARK: - Test helpers

    func offlineRuntime(
        environment: [String: String] = [:],
        hubTransport: any HTTPTransport = MockHubTransport(isPrivate: true, files: [:]),
        model: ScriptedCaptionModel? = nil,
        critic: ScriptedCaptionModel? = nil
    ) -> CaptionCommand.Runtime {
        CaptionCommand.Runtime(
            environment: environment,
            hubTokenFile: nil,
            hubEndpoint: HubClient.defaultEndpoint,
            hubTransport: hubTransport,
            modelTransport: hubTransport,
            resolveEndpoint: { spec, _, _, _ in
                if spec.model.contains("critic"), let critic {
                    return ResolvedEndpoint(client: critic, requested: spec.model, concurrency: 1)
                }
                guard let model else {
                    throw ConfigurationError("unexpected model invocation in offline test for '\(spec.spec)'")
                }
                return ResolvedEndpoint(client: model, requested: spec.model, concurrency: 1)
            }
        )
    }

    func writeSampleJob(
        at root: URL,
        profile: String,
        samples: [String: [String: String]?] = [
            "a.png": ["NORA7": "The woman on the left."],
            "clip.mp4": ["NORA7": "The woman turning in the hallway."],
            "unmapped.png": nil,
        ]
    ) throws -> URL {
        var sampleLines: [String] = []
        for key in samples.keys.sorted() {
            if let mapping = samples[key] ?? nil {
                sampleLines.append("  \(key):")
                for (trigger, locator) in mapping.sorted(by: { $0.key < $1.key }) {
                    sampleLines.append("    \(trigger): \"\(locator)\"")
                }
            } else {
                sampleLines.append("  \(key): null")
            }
        }
        let yaml = """
        profile: \(profile)
        concepts:
          - trigger: NORA7
            class_noun: woman
            target_concept: facial_identity
        samples:
        \(sampleLines.joined(separator: "\n"))
        """
        let url = root.appendingPathComponent("job.yaml")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data(yaml.utf8).write(to: url)
        return url
    }

    func parseObject(_ text: String) throws -> JSONObject {
        try #require(JSONValue(parsing: Data(text.utf8)).objectValue)
    }

    func makePNGBytes(red: UInt8 = 200) throws -> Data {
        let bytes = [UInt8](repeating: red, count: 16 * 16 * 4)
        guard let provider = CGDataProvider(data: Data(bytes) as CFData),
              let image = CGImage(
                  width: 16, height: 16, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: 16 * 4, space: CGColorSpaceCreateDeviceRGB(),
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue),
                  provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ) else {
            throw StudioError.message("Could not build test PNG.")
        }
        return try MediaEditor.png(image)
    }
}

actor ScriptedCaptionModel: ModelClient {
    nonisolated let requestedModel = "fake-model"
    private var replies: [String]
    private(set) var callCount = 0

    init(replies: [String]) {
        self.replies = replies
    }

    func request(
        instructions _: String,
        messages _: [ChatMessage],
        output _: OutputRequest,
        settings _: RequestSettings,
        onPartialText _: (@Sendable (String) async -> Void)?
    ) async throws -> ModelReply {
        callCount += 1
        guard !replies.isEmpty else {
            throw ModelError.malformedReply("No scripted reply left.")
        }
        return ModelReply(text: replies.removeFirst(), servedModel: "fake-served")
    }
}

actor MockHubTransport: HTTPTransport {
    let isPrivate: Bool
    var files: [String: Data]
    var treeMissing = false
    private(set) var committedPaths: [String] = []
    private(set) var committedFileBytes: [String: Data] = [:]

    init(isPrivate: Bool, files: [String: Data], treeMissing: Bool = false) {
        self.isPrivate = isPrivate
        self.files = files
        self.treeMissing = treeMissing
    }

    func send(_ request: URLRequest) async throws -> HTTPResponse {
        let method = request.httpMethod ?? "GET"
        let path = request.url?.path(percentEncoded: false) ?? ""
        if method == "POST", path == "/api/repos/create" {
            treeMissing = false
            return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: Data("{}".utf8))
        }
        if method == "GET", path.hasPrefix("/api/datasets/"), path.contains("/tree/") {
            if treeMissing { return HTTPResponse(status: 404) }
            let entries: [[String: Any]] = files.keys.sorted().map { name in
                ["type": "file", "path": name, "size": files[name]?.count ?? 0, "oid": "oid-\(name)"]
            }
            let body = try JSONSerialization.data(withJSONObject: entries)
            return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: body)
        }
        if method == "GET", path.hasPrefix("/api/datasets/") {
            let body = try JSONSerialization.data(withJSONObject: ["private": isPrivate])
            return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: body)
        }
        if method == "GET", path.hasPrefix("/datasets/"), let range = path.range(of: "/resolve/") {
            let afterResolve = String(path[range.upperBound...])
            if let slash = afterResolve.firstIndex(of: "/") {
                let filePath = String(afterResolve[afterResolve.index(after: slash)...])
                if let data = files[filePath] {
                    return HTTPResponse(status: 200, body: data)
                }
            }
            return HTTPResponse(status: 404)
        }
        if method == "POST", path.contains("/preupload/") {
            let raw = try JSONSerialization.jsonObject(with: request.httpBody ?? Data()) as? [String: Any]
            let requested = raw?["files"] as? [[String: Any]] ?? []
            let responseFiles = requested.map { ["path": $0["path"] ?? "", "uploadMode": "regular"] }
            let body = try JSONSerialization.data(withJSONObject: ["files": responseFiles])
            return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: body)
        }
        if method == "POST", path.contains("/commit/") {
            let text = String(data: request.httpBody ?? Data(), encoding: .utf8) ?? ""
            for line in text.split(separator: "\n") {
                if let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                   obj["key"] as? String == "file",
                   let value = obj["value"] as? [String: Any],
                   let filePath = value["path"] as? String {
                    committedPaths.append(filePath)
                    if let encoded = value["content"] as? String, let decoded = Data(base64Encoded: encoded) {
                        committedFileBytes[filePath] = decoded
                        files[filePath] = decoded
                    }
                }
            }
            let body = try JSONSerialization.data(withJSONObject: [
                "commitOid": "commit-offline-001",
                "commitUrl": "https://huggingface.co/datasets/artist/private-set/commit/commit-offline-001",
            ])
            return HTTPResponse(status: 200, headers: ["content-type": "application/json"], body: body)
        }
        return HTTPResponse(status: 404)
    }
}
