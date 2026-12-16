import ConceptCore
import Foundation

typealias CaptionEndpointResolver = @Sendable (
    EndpointSpec, ThinkingLevel, any KeyStore, any HTTPTransport
) throws -> ResolvedEndpoint

/// Headless native captioning CLI built directly on `ConceptCore`.
/// Shares the exact job schema, skill/profile loader, prompt builder, `Runner`, sidecar contract,
/// and private-default `HubFolderSink` used by ConceptStudio.
enum CaptionCommand {
    struct Runtime: Sendable {
        var environment: [String: String]
        var hubTokenFile: URL?
        var hubEndpoint: URL
        var hubTransport: any HTTPTransport
        var modelTransport: any HTTPTransport
        var resolveEndpoint: CaptionEndpointResolver

        static let live = Runtime(
            environment: ProcessInfo.processInfo.environment,
            hubTokenFile: FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(".cache/huggingface/token"),
            hubEndpoint: HubClient.defaultEndpoint,
            hubTransport: URLSessionTransport(),
            modelTransport: URLSessionTransport(),
            resolveEndpoint: { spec, thinking, keys, transport in
                try Endpoints.resolve(spec, thinking: thinking, keys: keys, transport: transport)
            }
        )
    }

    static func run(_ arguments: [String], runtime: Runtime = .live) async throws -> String {
        switch try CaptionCommandParser.parse(arguments) {
        case .help:
            return CaptionCommandParser.usage
        case let .validate(options):
            return try validate(options)
        case let .showPrompt(options):
            return try showPrompt(options)
        case let .run(options):
            return try await executeRun(options, runtime: runtime)
        case let .hfPull(options):
            let client = makeHubClient(runtime: runtime)
            let result = try await CaptionHubTransfer.pull(
                client: client,
                repo: RepoID(options.repoID),
                to: URL(fileURLWithPath: options.destinationPath, isDirectory: true),
                revision: options.revision,
                captionColumn: options.captionColumn,
                overwrite: options.overwrite
            )
            return try encodeJSON(result)
        case let .hfPushJob(options):
            let client = try requireWriteHubClient(runtime: runtime)
            let result = try await CaptionHubTransfer.pushJob(
                from: URL(fileURLWithPath: options.jobPath),
                client: client,
                repo: RepoID(options.repoID),
                revision: options.revision,
                message: options.commitMessage
            )
            return try encodeJSON(result)
        case let .hfFetchJob(options):
            let client = makeHubClient(runtime: runtime)
            let result = try await CaptionHubTransfer.fetchJob(
                client: client,
                repo: RepoID(options.repoID),
                to: URL(fileURLWithPath: options.destinationPath),
                revision: options.revision
            )
            return try encodeJSON(result)
        case let .hfWriteBack(options):
            let client = options.noPush
                ? makeHubClient(runtime: runtime)
                : try requireWriteHubClient(runtime: runtime)
            let summary = try await CaptionHubTransfer.writeBackProjectCaptions(
                imagesDirectory: URL(fileURLWithPath: options.imagesPath, isDirectory: true),
                client: client,
                repo: RepoID(options.repoID),
                revision: options.revision,
                captionColumn: options.captionColumn,
                message: options.commitMessage,
                push: !options.noPush
            )
            guard let text = String(data: JSONValue.object(summary).pythonDumpsData(indent: 2), encoding: .utf8) else {
                throw StudioError.message("Hub write-back summary could not be encoded as UTF-8.")
            }
            return text
        }
    }

    private static func validate(_ options: CaptionCommandAction.ValidateOptions) throws -> String {
        struct Report: Encodable {
            let valid: Bool
            let skill: String
            let profile: String
            let concepts: [String]
            let isDraft: Bool
            let sampleCount: Int
            let mappedCount: Int
            let unmappedCount: Int
        }
        let job = try Job.load(contentsOf: URL(fileURLWithPath: options.jobPath))
        let (skill, profileName, _) = try loadSkillAndProfile(
            job: job, skillOverride: options.skillPath, profileOverride: options.profile
        )
        if let endpoints = job.endpoints {
            try validateEndpointSpec(endpoints.captioner)
            if let critic = endpoints.critic { try validateEndpointSpec(critic) }
        }
        let mapped = job.samples.values.count { $0 != nil }
        return try encodeJSON(Report(
            valid: true,
            skill: skill.name,
            profile: profileName,
            concepts: job.triggers,
            isDraft: job.concepts.isEmpty,
            sampleCount: job.samples.count,
            mappedCount: mapped,
            unmappedCount: job.samples.count - mapped
        ))
    }

    private static func showPrompt(_ options: CaptionCommandAction.ShowPromptOptions) throws -> String {
        let job = try Job.load(contentsOf: URL(fileURLWithPath: options.jobPath))
        try job.requireConcepts()
        guard let mapping = job.mapping(for: options.sampleID) else {
            throw ConfigurationError(
                "sample '\(options.sampleID)' has no mapping in \(options.jobPath); map it before inspecting prompts."
            )
        }
        let (skill, _, profileText) = try loadSkillAndProfile(
            job: job, skillOverride: options.skillPath, profileOverride: options.profile
        )
        let isVideo = Sources.isVideo(Sources.suffix(of: options.sampleID))
        if options.critic {
            return try Prompt.criticInstructions(
                skill: skill, profileText: profileText, job: job, mapping: mapping, isVideo: isVideo
            )
        }
        return try Prompt.captionerInstructions(
            skill: skill, profileText: profileText, job: job, mapping: mapping, isVideo: isVideo
        )
    }

    private static func executeRun(
        _ options: CaptionCommandAction.RunOptions,
        runtime: Runtime
    ) async throws -> String {
        let job = try Job.load(contentsOf: URL(fileURLWithPath: options.jobPath))
        try job.requireConcepts()
        let (skill, profileName, _) = try loadSkillAndProfile(
            job: job, skillOverride: options.skillPath, profileOverride: options.profile
        )
        let origin = try await openOrigin(options: options, runtime: runtime)
        let onlySet = options.only.isEmpty ? nil : Set(options.only)
        if options.dryRun {
            return try await runDryRun(
                job: job, skill: skill, profileName: profileName, origin: origin, options: options, only: onlySet
            )
        }

        let keys = EnvironmentKeyStore(environment: runtime.environment)
        let captionerSpec = try resolvedSpec(
            override: options.endpoint, fallback: job.endpoints?.captioner, keys: keys, required: true
        )!
        let criticSpec = try resolvedSpec(
            override: options.criticEndpoint, fallback: job.endpoints?.critic, keys: keys, required: false
        )
        let captioner = try runtime.resolveEndpoint(
            captionerSpec, job.captionerThinking, keys, runtime.modelTransport
        )
        let critic = try criticSpec.map {
            try runtime.resolveEndpoint($0, job.criticThinking, keys, runtime.modelTransport)
        }
        let runner = try Runner(
            job: job,
            captioner: captioner,
            critic: critic,
            skill: skill,
            profile: options.profile,
            concurrency: options.concurrency,
            overwrite: options.overwrite
        )

        let summary = try await driveRunner(
            runner: runner, origin: origin, options: options, only: onlySet, runtime: runtime
        )
        return try formatRunSummary(summary, outPath: options.outPath)
    }

    private static func runDryRun(
        job: Job,
        skill: Skill,
        profileName: String,
        origin: HubFolderSink.Origin,
        options: CaptionCommandAction.RunOptions,
        only: Set<String>?
    ) async throws -> String {
        struct DryRunReport: Encodable {
            let dryRun: Bool
            let skill: String
            let profile: String
            let sourceCount: Int
            let selectedCount: Int
            let mappedCount: Int
            let needsMapping: [String]
            let destination: String
        }
        let allIDs: [String] = switch origin {
        case let .folder(folder): try await folder.sampleIDs()
        case let .hub(hub): try await hub.sampleIDs()
        }
        let selected = only.map { wanted in allIDs.filter { wanted.contains($0) } } ?? allIDs
        let unmapped = job.unmapped(selected)
        let destination: String = if let out = options.outPath {
            out
        } else if let toRepo = options.toRepoID {
            "hub:\(toRepo) (private)"
        } else if let repo = options.repoID {
            "hub:\(repo) (private write-back)"
        } else {
            "none"
        }
        return try encodeJSON(DryRunReport(
            dryRun: true,
            skill: skill.name,
            profile: profileName,
            sourceCount: allIDs.count,
            selectedCount: selected.count,
            mappedCount: selected.count - unmapped.count,
            needsMapping: unmapped,
            destination: destination
        ))
    }

    private static func driveRunner(
        runner: Runner,
        origin: HubFolderSink.Origin,
        options: CaptionCommandAction.RunOptions,
        only: Set<String>?,
        runtime: Runtime
    ) async throws -> RunSummary {
        if let outPath = options.outPath {
            if case let .hub(hub) = origin {
                try CaptionHubTransfer.rejectCollidingStems(in: hub.files.map(\.path), flattenDirectories: true)
            }
            let sink = try SidecarSink(directory: URL(fileURLWithPath: outPath, isDirectory: true))
            switch origin {
            case let .folder(folder):
                return try await runner.run(source: folder, sink: sink, only: only)
            case let .hub(hub):
                return try await runner.run(source: hub, sink: sink, only: only)
            }
        }
        let client = options.noPush
            ? makeHubClient(runtime: runtime)
            : try requireWriteHubClient(runtime: runtime)
        let targetRepo = try options.toRepoID.map(RepoID.init)
        if let targetRepo {
            try await CaptionHubTransfer.verifyTargetRepoIsNewOrEmpty(
                client: client, repo: targetRepo, revision: options.revision
            )
        } else if case let .hub(hub) = origin {
            try await CaptionHubTransfer.rejectNestedMetadata(
                client: client, repo: hub.repo, revision: options.revision
            )
            try CaptionHubTransfer.rejectCollidingStems(in: hub.files.map(\.path), flattenDirectories: false)
        }
        let sink = try HubFolderSink(
            client: client,
            repo: targetRepo,
            origin: origin,
            captionColumn: options.captionColumn,
            revision: options.revision,
            private: nil,
            commitMessage: options.commitMessage,
            push: !options.noPush
        )
        switch origin {
        case let .folder(folder):
            return try await runner.run(source: folder, sink: sink, only: only)
        case let .hub(hub):
            return try await runner.run(source: hub, sink: sink, only: only)
        }
    }

    private static func formatRunSummary(_ summary: RunSummary, outPath: String?) throws -> String {
        var countsObject: JSONObject = [:]
        for status in SampleStatus.allCases {
            if let count = summary.counts()[status], count > 0 {
                countsObject[status.rawValue] = .int(count)
            }
        }
        let outcomeValues: [JSONValue] = summary.outcomes.map { outcome in
            .object([
                "sample_id": .string(outcome.sampleID),
                "status": .string(outcome.status.rawValue),
                "notes": .array(outcome.notes.map(JSONValue.string)),
            ])
        }
        let payload = JSONValue.object([
            "counts": .object(countsObject),
            "elapsed_seconds": .double((summary.elapsed * 1000).rounded() / 1000),
            "outcomes": .array(outcomeValues),
            "sink": .object(summary.sink),
        ])
        let data = payload.pythonDumpsData(indent: 2)
        if let outPath {
            let summaryURL = URL(fileURLWithPath: outPath, isDirectory: true)
                .appendingPathComponent("_summary.json")
            try AtomicFile.write(data, to: summaryURL)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw StudioError.message("Run summary could not be encoded as UTF-8.")
        }
        return text
    }

    private static func openOrigin(
        options: CaptionCommandAction.RunOptions,
        runtime: Runtime
    ) async throws -> HubFolderSink.Origin {
        if let imagesPath = options.imagesPath {
            return try .folder(LocalFolderSource(directory: URL(fileURLWithPath: imagesPath, isDirectory: true)))
        }
        guard let repoID = options.repoID else {
            throw ConfigurationError("Specify --images DIR or --repo OWNER/NAME.")
        }
        let client = makeHubClient(runtime: runtime)
        let hub = try await HubFolderSource.open(
            client: client,
            repo: RepoID(repoID),
            revision: options.revision,
            captionColumn: options.captionColumn
        )
        return .hub(hub)
    }

    private static func loadSkillAndProfile(
        job: Job,
        skillOverride: String?,
        profileOverride: String?
    ) throws -> (skill: Skill, profileName: String, profileText: String) {
        let skill: Skill = if let skillOverride {
            try Skills.load(path: skillOverride, relativeTo: nil)
        } else {
            try Skills.load(path: job.skill, relativeTo: job.directory)
        }
        let profileName = profileOverride ?? job.profile
        let profileBase = profileOverride == nil ? job.directory : nil
        let profileText = try skill.profile(profileName, relativeTo: profileBase)
        return (skill, profileName, profileText)
    }

    private static func resolvedSpec(
        override: String?,
        fallback: EndpointSpec?,
        keys: EnvironmentKeyStore,
        required: Bool
    ) throws -> EndpointSpec? {
        var spec: EndpointSpec
        if let override {
            spec = try Endpoints.parseSpec(override)
        } else if let fallback {
            spec = fallback
        } else if required {
            throw ConfigurationError("captioner endpoint is required in job.yaml or via --endpoint PROVIDER:MODEL.")
        } else {
            return nil
        }
        if spec.kind == "vllm", spec.baseURL == nil, let envBase = keys.vllmBaseURL {
            spec.baseURL = envBase
        }
        return spec
    }

    private static func validateEndpointSpec(_ spec: EndpointSpec) throws {
        // Validate kind and base_url rules without requiring live provider keys during `validate`.
        let dummyKeys = StaticKeyStore(
            [
                .google: "validate",
                .anthropic: "validate",
                .openai: "validate",
                .openrouter: "validate",
                .vercel: "validate",
                .gateway: "pylf_v1_us_validate",
                .vllm: "validate",
            ],
            vllmBaseURL: spec.baseURL ?? "http://127.0.0.1:8000/v1"
        )
        var checkSpec = spec
        if checkSpec.kind == "vllm", checkSpec.baseURL == nil {
            checkSpec.baseURL = "http://127.0.0.1:8000/v1"
        }
        _ = try Endpoints.resolve(checkSpec, keys: dummyKeys)
    }

    private static func makeHubClient(runtime: Runtime) -> HubClient {
        HubClient(
            token: CaptionHubTransfer.hubToken(environment: runtime.environment, tokenFile: runtime.hubTokenFile),
            endpoint: runtime.hubEndpoint,
            transport: runtime.hubTransport
        )
    }

    private static func requireWriteHubClient(runtime: Runtime) throws -> HubClient {
        guard let token = CaptionHubTransfer.hubToken(
            environment: runtime.environment, tokenFile: runtime.hubTokenFile
        ) else {
            throw ConfigurationError(
                "Hugging Face write access requires HF_TOKEN (or a saved token from `hf auth login`)."
            )
        }
        return HubClient(token: token, endpoint: runtime.hubEndpoint, transport: runtime.hubTransport)
    }

    private static func encodeJSON(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(value)
        guard let text = String(data: data, encoding: .utf8) else {
            throw StudioError.message("Command output could not be encoded as UTF-8.")
        }
        return text
    }
}
