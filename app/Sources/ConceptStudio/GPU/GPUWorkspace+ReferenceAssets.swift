import ConceptCore
import Foundation
import ShotsMedia

extension ReferenceAssetPaths {
    static func confinedURL(
        relativePath: String,
        in rootDirectory: URL,
        requireExisting: Bool = true
    ) -> URL? {
        guard !relativePath.hasPrefix("~"), let url = ReferenceAssetCatalog.safeRelativeURL(
                  relativePath,
                  base: rootDirectory
              ),
              !requireExisting || FileManager.default.fileExists(atPath: url.path) else { return nil }
        return url
    }

    static func isConfined(_ url: URL, in rootDirectory: URL) -> Bool {
        guard url.isFileURL else { return false }
        let standardized = url.standardizedFileURL.path
        let resolvedRoot = rootDirectory.resolvingSymlinksInPath().standardizedFileURL.path
        let resolvedPrefix = resolvedRoot.hasSuffix("/") ? resolvedRoot : resolvedRoot + "/"
        let rawRoot = rootDirectory.standardizedFileURL.path
        let rawPrefix = rawRoot.hasSuffix("/") ? rawRoot : rawRoot + "/"
        let relative: String
        if standardized.hasPrefix(resolvedPrefix) {
            relative = String(standardized.dropFirst(resolvedPrefix.count))
        } else if standardized.hasPrefix(rawPrefix) {
            relative = String(standardized.dropFirst(rawPrefix.count))
        } else {
            return false
        }
        return confinedURL(relativePath: relative, in: rootDirectory, requireExisting: true) != nil
    }
}

struct ReferenceAssetBuildInput: Codable, Equatable, Sendable {
    let sampleID: String
    let fileURL: URL
    let kind: RefPackMediaKind
    var maskURL: URL?
    var originalURL: URL?
}

struct ReferenceAssetBuildRequest: Codable, Equatable, Sendable {
    let slug: String
    let name: String
    var trigger: String?
    let config: ConceptReferenceConfig
    let visualInputs: [ReferenceAssetBuildInput]
    let audioInput: ReferenceAssetBuildInput?
}

struct ReferenceAssetBuildOutcome: Equatable, Sendable {
    let buildID: String
    let slug: String
    let relativeDirectory: String
    let outputDirectory: URL
    let receipt: ReferenceAssetReceipt
}

extension GPUWorkspace {
    static let referenceAssetServiceName = "build-reference-asset"

    var referenceAssetUnavailableReason: String? {
        if demoMode {
            return "The demo has no cloud GPU to build reference assets on. Open a project and rent an AI Toolkit GPU."
        }
        if needsAgentImageSwap { return nil }
        if !hasRunningPod || agent == nil {
            return "Building reference assets runs on an AI Toolkit cloud GPU. "
                + "Rent one on the Cloud GPU screen, then come back here."
        }
        if isTraining { return "The cloud GPU is training. Build reference assets after the run finishes." }
        if isBusy || isStopping {
            return "The cloud GPU is busy with another action. Try again when it finishes."
        }
        return unavailableServicesReason(referenceAssetServices)
    }

    var referenceAssetHourlyRate: Double? {
        let rate = saved?.hourlyRate ?? pod?.cost ?? 0
        return rate > 0 ? rate : nil
    }

    nonisolated static func validateReferenceAssetRequest(
        _ request: ReferenceAssetBuildRequest,
        in projectDirectory: URL? = nil
    ) throws {
        guard ReferenceAssetSlug.isValid(request.slug) else {
            throw StudioError.message("Reference asset slug ‘\(request.slug)’ is invalid.")
        }
        guard !request.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw StudioError.message("Reference asset name cannot be blank.")
        }
        guard !request.config.requestedFormats.isEmpty else {
            throw StudioError.message("Enable at least one output format (RefPack or v5 RefMod).")
        }
        let totalSources = request.visualInputs.count + (request.audioInput == nil ? 0 : 1)
        guard (1 ... 256).contains(totalSources) else {
            throw StudioError.message("Select between 1 and 256 reference sources before building.")
        }
        try validateRoleInputs(request)
        if let audio = request.audioInput {
            let ext = audio.fileURL.pathExtension.lowercased()
            guard ReferenceAssetPaths.supportedAudioExtensions.contains(ext) else {
                throw StudioError.message("Unsupported audio format ‘.\(ext)’. Choose WAV, FLAC, MP3, M4A or OGG.")
            }
        }
        if let projectDirectory { try validateInputConfinement(request, in: projectDirectory) }
    }

    private nonisolated static func validateRoleInputs(_ request: ReferenceAssetBuildRequest) throws {
        let role = request.config.role
        if role == .audio {
            guard request.visualInputs.isEmpty, request.audioInput != nil else {
                throw StudioError.message("The Audio role requires an audio clip and cannot include visual files.")
            }
            return
        }
        guard let required = role.requiredMediaKind else { return }
        guard !request.visualInputs.isEmpty else {
            throw StudioError.message(
                "Select at least one \(required.rawValue) sample for the \(role.displayName) role."
            )
        }
        guard request.visualInputs.allSatisfy({ $0.kind == required }) else {
            throw StudioError.message("The \(role.displayName) role accepts \(required.rawValue) references only.")
        }
    }

    private nonisolated static func validateInputConfinement(
        _ request: ReferenceAssetBuildRequest,
        in projectDirectory: URL
    ) throws {
        for input in request.visualInputs {
            guard ReferenceAssetPaths.isConfined(input.fileURL, in: projectDirectory) else {
                throw StudioError.message("Reference source ‘\(input.sampleID)’ is missing or outside this project.")
            }
            if let mask = input.maskURL, !ReferenceAssetPaths.isConfined(mask, in: projectDirectory) {
                throw StudioError.message("Training mask for ‘\(input.sampleID)’ is outside this project.")
            }
        }
        if let audio = request.audioInput, !ReferenceAssetPaths.isConfined(audio.fileURL, in: projectDirectory) {
            throw StudioError.message("Audio reference ‘\(audio.sampleID)’ is missing or outside this project.")
        }
    }

    nonisolated static func referenceBuildID() -> String {
        "refasset-" + UUID().uuidString.prefix(12).lowercased()
    }

    func buildReferenceAsset(
        _ request: ReferenceAssetBuildRequest,
        in projectDirectory: URL,
        runID proposedRunID: String = GPUWorkspace.referenceBuildID(),
        record: @MainActor (ReferenceAssetBuildOutcome) throws -> Void = { _ in },
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetBuildOutcome {
        try Self.validateReferenceAssetRequest(request, in: projectDirectory)
        guard await reviewLicence(for: .referenceBuild, model: modelTable.nativeRecipeRow(.minimaxH3))
        else { throw CancellationError() }
        let job = try await beginComputeJob(
            .referenceBuild,
            in: projectDirectory,
            remoteID: proposedRunID,
            detail: request.name,
            request: .reference(request)
        )
        let runID = computeJobs?.records.first { $0.id == job }?.remoteID ?? proposedRunID
        defer { finishComputePreparation(job) }
        let revision = agentStartRevision
        guard let agent, hasRunningPod else {
            throw StudioError.message(referenceAssetUnavailableReason ?? "Rent a cloud GPU before building.")
        }
        try await confirmAvailableComputeServices(requireServices(referenceAssetServices, from: agent))
        if let reason = referenceAssetUnavailableReason { throw StudioError.message(reason) }
        isBusy = true
        beginAppWork()
        defer {
            isBusy = false
            endAppWork()
        }
        try await requireJobProtection(job, remoteID: runID)
        let manifest = try await stageReferenceAssetUploads(
            request: request, runID: runID, agent: agent, progress: progress
        )
        try await startAndWaitReferenceAssetService(
            runID: runID, manifest: manifest, agent: agent, job: job, revision: revision, progress: progress
        )
        try requireCurrentAgentStart(revision)
        try updateComputeJob(job, .collecting)
        let outcome = try await downloadReferenceAssetOutputs(
            runID: runID, slug: request.slug, projectDirectory: projectDirectory, agent: agent, progress: progress
        )
        try requireCurrentAgentStart(revision)
        try record(outcome) // the job stays collecting, and recoverable, until the project knows the build
        try updateComputeJob(job, .done, detail: outcome.relativeDirectory)
        return outcome
    }

    private func stageReferenceAssetUploads(
        request: ReferenceAssetBuildRequest,
        runID: String,
        agent: any PodAgent,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetManifest {
        var manifestSources: [ReferenceAssetManifestSource] = []
        let totalItems = request.visualInputs.count + (request.audioInput == nil ? 0 : 1)
        var uploadedIndex = 0
        for (index, input) in request.visualInputs.enumerated() {
            try Task.checkCancellation()
            uploadedIndex += 1
            let ext = input.fileURL.pathExtension.lowercased()
            let stagedName = String(format: "s%04d.%@", index + 1, ext)
            let size = try Int64(input.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            progress("Uploading \(input.sampleID) (\(uploadedIndex) of \(totalItems))…")
            try await agent.upload(name: runID, fileName: stagedName, from: input.fileURL, size: size)
            var stagedMask: String?
            if request.config.includeRefMod, request.config.useMasksForRefMod, let maskURL = input.maskURL {
                let maskName = String(format: "m%04d.png", index + 1)
                let maskSize = try Int64(maskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                try await agent.upload(name: runID, fileName: maskName, from: maskURL, size: maskSize)
                stagedMask = maskName
            }
            manifestSources.append(ReferenceAssetManifestSource(
                filename: stagedName, kind: input.kind, maskFilename: stagedMask, originalName: input.sampleID
            ))
        }
        if let audio = request.audioInput {
            try Task.checkCancellation()
            uploadedIndex += 1
            let stagedName = "a0001.\(audio.fileURL.pathExtension.lowercased())"
            let size = try Int64(audio.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            progress("Uploading voice reference \(audio.sampleID) (\(uploadedIndex) of \(totalItems))…")
            try await agent.upload(name: runID, fileName: stagedName, from: audio.fileURL, size: size)
            manifestSources.append(ReferenceAssetManifestSource(
                filename: stagedName, kind: .audio, maskFilename: nil, originalName: audio.sampleID
            ))
        }
        let manifest = ReferenceAssetManifest(
            slug: request.slug, name: request.name, trigger: request.trigger,
            role: request.config.role, conceptType: request.config.role.refModConceptType,
            description: String(request.config.referenceDescription.prefix(4000)),
            formats: request.config.requestedFormats,
            referenceMegapixels: request.config.referenceMegapixels,
            refModResolution: request.config.refModResolution,
            refModMaxTokens: request.config.refModMaxTokens,
            refModBudgetPolicy: .error,
            refModBackgroundRetention: request.config.backgroundRetention,
            videoFramePolicy: request.config.videoFramePolicy,
            sources: manifestSources
        )
        try await uploadManifest(manifest, runID: runID, agent: agent)
        return manifest
    }

    private func uploadManifest(_ manifest: ReferenceAssetManifest, runID: String, agent: any PodAgent) async throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(manifest)
        let tempURL = FileManager.default.temporaryDirectory
            .appendingPathComponent("refasset-manifest-\(UUID().uuidString).json")
        try data.write(to: tempURL, options: .atomic)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await agent.upload(name: runID, fileName: "manifest.json", from: tempURL, size: Int64(data.count))
    }

    private func startAndWaitReferenceAssetService(
        runID: String,
        manifest: ReferenceAssetManifest,
        agent: any PodAgent,
        job: UUID?, revision: Int,
        progress: @escaping @MainActor (String) -> Void
    ) async throws {
        let plan = try await agent.plan()
        try await prepareCaptionServerForTraining(agent, plan: plan)
        let params = try await paramsWithFreshHubToken(
            ["run_id": .string(runID), "upload": .string(runID)],
            service: Self.referenceAssetServiceName,
            agent: agent
        )
        let service = Self.referenceAssetServiceName
        var started = false
        do {
            try requireCurrentAgentStart(revision)
            try await startComputeService(
                service,
                agent: agent,
                gpus: [plan.train?.gpus.first ?? 0],
                params: params,
                job: job
            )
            started = true
            try requireCurrentAgentStart(revision)
            try updateComputeJob(job, .submitted)
            progress(
                "Encoding \(manifest.name) on the cloud GPU. "
                    + "First run downloads the ~5.2 GB MiniMax H3 Video VAE to pod storage."
            )
            try await waitForService(service, runID: runID) {
                guard let log = try? await agent.runLog(runID: runID),
                      let state = ReferenceAssetBuildProgress.parse(log: log) else { return }
                progress(state.text)
            }
        } catch {
            let cancelled = error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled
            if cancelled {
                // Run stop in an uncancelled task so URLSession sends POST /stop instead of aborting immediately.
                await Task {
                    if let current = try? await agent.services().first(where: { $0.name == service }),
                       current.runID == runID, current.active {
                        try? await agent.stop(service)
                    }
                }.value
                throw CancellationError()
            }
            if started, let log = try? await agent.runLog(runID: runID),
               let detail = ReferenceAssetBuildProgress.errorMessage(log: log) {
                try requireCurrentAgentStart(revision)
                try updateComputeJob(job, .failed, detail: detail)
                throw StudioError.message("Reference asset build failed: \(detail)")
            }
            throw error
        }
    }

    func downloadReferenceAssetOutputs(
        runID: String,
        slug: String,
        projectDirectory: URL,
        agent: any PodAgent,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetBuildOutcome {
        let files = try await agent.runFiles(runID: runID)
        guard !files.isEmpty else {
            throw StudioError.message("The cloud GPU returned no files for reference asset build \(runID).")
        }
        let destination = ReferenceAssetPaths.buildFolder(slug: slug, buildID: runID, in: projectDirectory)
        // A build is published with one rename, so an existing folder is an earlier complete collection whose
        // job was not yet marked done (the app quit, or recording it failed). Reuse it when it still matches.
        if FileManager.default.fileExists(atPath: destination.path) {
            return try publishedReferenceBuild(at: destination, runID: runID, slug: slug, files: files)
        }
        // Download into a hidden sibling, which the Shots catalog skips, and publish it with one rename
        // once the receipt and every artifact it lists have arrived. A cancelled or failed download then
        // never replaces the previous complete build with a partial one.
        let staging = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial", isDirectory: true)
        let manager = FileManager.default
        try manager.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? manager.removeItem(at: staging) }
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress("Downloading \(file.path) (\(index + 1) of \(files.count))…")
            try await download(file, runID: runID, into: staging, agent: agent)
        }
        guard files.contains(where: { $0.path == "receipt.json" }) else {
            throw StudioError.message("Reference asset build \(runID) did not produce receipt.json.")
        }
        let receipt = try verifiedReferenceReceipt(in: staging, runID: runID, files: files)
        try Task.checkCancellation()
        try manager.moveItem(at: staging, to: destination)
        return ReferenceAssetBuildOutcome(
            buildID: runID, slug: slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: slug, buildID: runID),
            outputDirectory: destination, receipt: receipt
        )
    }
}

@MainActor
extension StudioSession {
    func saveReferenceConfig(_ config: ConceptReferenceConfig, for trigger: String) {
        updateProjectState { state in
            state.referenceConfigs[trigger] = config
        }
    }

    func importVoiceReferenceClip(from sourceURL: URL, slug: String) throws -> String {
        guard let project else { throw StudioError.message("Open a project before choosing an audio clip.") }
        let ext = sourceURL.pathExtension.lowercased()
        guard ReferenceAssetPaths.supportedAudioExtensions.contains(ext) else {
            throw StudioError.message("Choose a WAV, FLAC, MP3, M4A or OGG audio clip.")
        }
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let data = try Data(contentsOf: sourceURL)
        let folder = ReferenceAssetPaths.audioFolder(in: project.directory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let stem = ReferenceAssetSlug.sanitize(sourceURL.deletingPathExtension().lastPathComponent)
        let fileName = "\(slug)-\(stem).\(ext)"
        try AtomicFile.write(data, to: folder.appendingPathComponent(fileName))
        return "\(ProjectAppState.folderName)/\(ReferenceAssetPaths.rootFolderName)/"
            + "\(ReferenceAssetPaths.audioFolderName)/\(fileName)"
    }

    nonisolated static func makeReferenceAssetBuildRequest(
        for concept: Concept,
        config: ConceptReferenceConfig,
        in project: StudioProject,
        built: [BuiltReferenceAsset] = [],
        records: [ReferenceAssetRecord]? = nil
    ) throws -> ReferenceAssetBuildRequest {
        let slug = try ReferenceAssetSlug.forConcept(concept.trigger, among: project.job.concepts)
        let existing = records ?? ProjectReferenceLibrary.records(in: project.directory)
        guard !existing.contains(where: { asset in
            asset.slug.caseInsensitiveCompare(slug) == .orderedSame
                && asset.receipt.trigger != concept.trigger
                && ProjectReferenceLibrary.owner(of: asset, in: project.directory, built: built)?.trigger
                != concept.trigger
        }) else { throw StudioError.message("A project reference already uses the slug ‘\(slug)’.") }
        let visualInputs: [ReferenceAssetBuildInput]
        if config.role == .audio {
            visualInputs = []
        } else {
            let compatible = ConceptReferenceConfig.compatibleMediaNames(config.selectedMediaNames, for: config.role)
            let selected = compatible.compactMap { name in project.images.first { $0.id == name } }
            let masks = ReferenceMaskAudit.validMasks(for: selected, in: project.directory)
            visualInputs = selected.map { image in
                let kind: RefPackMediaKind = Sources.isVideo(Sources.suffix(of: image.id)) ? .video : .image
                return ReferenceAssetBuildInput(
                    sampleID: image.id, fileURL: image.url, kind: kind, maskURL: masks[image.id]
                )
            }
        }
        let audioInput: ReferenceAssetBuildInput?
        if let relative = config.voiceClipRelativePath, !relative.isEmpty {
            guard let confinedURL = config.voiceClipURL(in: project.directory) else {
                throw StudioError.message(
                    "The configured audio reference clip is missing or outside this project. Choose it again."
                )
            }
            audioInput = ReferenceAssetBuildInput(
                sampleID: confinedURL.lastPathComponent, fileURL: confinedURL, kind: .audio
            )
        } else {
            audioInput = nil
        }
        return ReferenceAssetBuildRequest(
            slug: slug, name: concept.trigger, trigger: concept.trigger,
            config: config, visualInputs: visualInputs, audioInput: audioInput
        )
    }

    @discardableResult
    func draftReferenceDescription(
        concept: Concept,
        role: RefPackRole,
        sampleURLs: [URL],
        apply: @escaping @MainActor (String) -> Void,
        onFailure: @escaping @MainActor (String) -> Void,
        onCancelled: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        let started = perform("Drafting reference description…") {
            var settled = false
            defer { if !settled { onCancelled() } }
            do {
                let assistant = try StudioAssistant(endpoint: self.endpoint(), demo: self.demoMode)
                let drafted = try await assistant.draftReferenceDescription(
                    concept: concept, role: role, sampleURLs: sampleURLs
                )
                settled = true
                apply(drafted)
                self.message = "Reference description drafted. Review and edit before building."
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                throw CancellationError()
            } catch {
                settled = true
                onFailure(Self.describe(error))
                self.message = ""
            }
        }
        guard started else {
            onFailure(errorMessage ?? "Another action is already in progress.")
            return nil
        }
        return task
    }

    @discardableResult
    func buildReferenceAsset(
        for concept: Concept,
        config: ConceptReferenceConfig,
        approvedCuts: ApprovedCharacterCuts? = nil,
        onProgress: @escaping @MainActor (String) -> Void,
        onSuccess: @escaping @MainActor (BuiltReferenceAsset) -> Void,
        onFailure: @escaping @MainActor (String) -> Void,
        onCancelled: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        guard let project else {
            onFailure("Open a project before building a reference asset.")
            return nil
        }
        let request: ReferenceAssetBuildRequest
        do {
            request = try Self.makeReferenceAssetBuildRequest(
                for: concept, config: config, in: project, built: projectState.builtReferenceAssets
            )
        } catch {
            onFailure(Self.describe(error))
            return nil
        }
        return buildReferenceAsset(
            request, approvedCuts: approvedCuts, onProgress: onProgress, onSuccess: onSuccess,
            onFailure: onFailure, onCancelled: onCancelled
        )
    }

    @discardableResult
    func buildReferenceAsset(
        _ request: ReferenceAssetBuildRequest,
        in directory: URL? = nil,
        approvedCuts: ApprovedCharacterCuts? = nil,
        onProgress: @escaping @MainActor (String) -> Void,
        onSuccess: @escaping @MainActor (BuiltReferenceAsset) -> Void,
        onFailure: @escaping @MainActor (String) -> Void,
        onCancelled: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        guard let destination = directory ?? project?.directory else {
            onFailure("Open a project before building a reference asset.")
            return nil
        }
        let started = perform("Building reference asset for \(request.name)…") {
            var settled = false
            defer { if !settled { onCancelled() } }
            do {
                try GPUWorkspace.validateReferenceAssetRequest(request)
                let buildID = GPUWorkspace.referenceBuildID()
                let folder = try ProjectReferenceSources.folder(
                    for: request.slug, buildID: buildID, in: destination
                )
                var completed = false
                defer {
                    let queued = self.compute.jobs.records.contains { $0.remoteID == buildID && $0.state == .waiting }
                    if !completed, !queued { try? FileManager.default.removeItem(at: folder) }
                }
                let copying = Task.detached(priority: .userInitiated) {
                    try ProjectReferenceSources.store(request, approvedCuts: approvedCuts, in: folder)
                }
                let staged = try await withTaskCancellationHandler {
                    try await copying.value
                } onCancel: {
                    copying.cancel()
                }
                try Task.checkCancellation()
                var recorded: BuiltReferenceAsset?
                let outcome = try await self.gpu.buildReferenceAsset(
                    staged, in: destination, runID: buildID,
                    record: { outcome in
                        let built = BuiltReferenceAsset(
                            buildID: outcome.buildID, slug: outcome.slug, trigger: request.trigger ?? "",
                            relativeDirectory: outcome.relativeDirectory, receipt: outcome.receipt, createdAt: Date()
                        )
                        recorded = built
                        if let trigger = request.trigger, self.project?.directory == destination {
                            self.updateProjectState { state in
                                state.referenceConfigs[trigger] = request.config
                                state.builtReferenceAssets.append(built)
                            }
                        }
                    },
                    progress: { line in
                        self.message = line
                        onProgress(line)
                    }
                )
                completed = true
                let built = recorded ?? BuiltReferenceAsset(
                    buildID: outcome.buildID, slug: outcome.slug, trigger: request.trigger ?? "",
                    relativeDirectory: outcome.relativeDirectory, receipt: outcome.receipt, createdAt: Date()
                )
                settled = true
                self.message = "Built reference asset \(built.slug)."
                onSuccess(built)
            } catch is ComputeJobWaiting {
                settled = true
                onCancelled()
                self.message = "Reference build queued in Compute."
            } catch where error is CancellationError || (error as? URLError)?.code == .cancelled || Task.isCancelled {
                throw CancellationError()
            } catch {
                settled = true
                onFailure(Self.describe(error))
                self.message = ""
            }
        }
        guard started else {
            onFailure(errorMessage ?? "Another action is already in progress.")
            return nil
        }
        return task
    }
}
