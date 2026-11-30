import ConceptCore
import Foundation

struct ReferenceAssetBuildProgress: Equatable, Sendable {
    let text: String

    static func parse(log: String) -> ReferenceAssetBuildProgress? {
        for rawLine in log.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[refasset] ") else { continue }
            let rest = String(line.dropFirst("[refasset] ".count))
            if rest.hasPrefix("complete ") {
                return ReferenceAssetBuildProgress(text: "Finalizing reference asset outputs…")
            }
            if rest.hasPrefix("wrote ") {
                let target = rest.dropFirst("wrote ".count).split(separator: " ").first.map(String.init) ?? "artifact"
                return ReferenceAssetBuildProgress(text: "Wrote \(target) on the cloud GPU.")
            }
            if rest.hasPrefix("encoded ") {
                let detail = String(rest.dropFirst("encoded ".count))
                return ReferenceAssetBuildProgress(text: "Encoding on the cloud GPU: \(detail)")
            }
            if rest.hasPrefix("starting") {
                return ReferenceAssetBuildProgress(text: "Loading MiniMax H3 VAE on the cloud GPU…")
            }
        }
        return nil
    }

    static func errorMessage(log: String) -> String? {
        let prefix = "[refasset] error:"
        for rawLine in log.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(prefix) {
                let detail = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !detail.isEmpty { return detail }
            }
        }
        return nil
    }
}

struct ReferenceAssetBuildInput: Equatable, Sendable {
    let sampleID: String
    let fileURL: URL
    let kind: RefPackMediaKind
    let maskURL: URL?

    init(sampleID: String, fileURL: URL, kind: RefPackMediaKind, maskURL: URL? = nil) {
        self.sampleID = sampleID
        self.fileURL = fileURL
        self.kind = kind
        self.maskURL = maskURL
    }
}

struct ReferenceAssetBuildRequest: Equatable, Sendable {
    let slug: String
    let name: String
    let trigger: String?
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
    let downloadedPaths: [String]
}

extension GPUWorkspace {
    static let referenceAssetServiceName = "build-reference-asset"

    var referenceAssetUnavailableReason: String? {
        if demoMode {
            return "The demo has no cloud GPU to build reference assets on. Open a project and rent an AI Toolkit GPU."
        }
        if !hasRunningPod || agent == nil {
            return "Building reference assets runs on an AI Toolkit cloud GPU. "
                + "Rent one on the Cloud GPU screen, then come back here."
        }
        if isTraining {
            return "The cloud GPU is training. Build reference assets after the run finishes."
        }
        if isBusy || isStopping {
            return "The cloud GPU is busy with another action. Try again when it finishes."
        }
        return unavailableServicesReason(referenceAssetServices)
    }

    var referenceAssetHourlyRate: Double? {
        let rate = saved?.hourlyRate ?? pod?.cost ?? 0
        return rate > 0 ? rate : nil
    }

    static func validateReferenceAssetRequest(_ request: ReferenceAssetBuildRequest) throws {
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
        guard totalSources >= 1, totalSources <= 256 else {
            throw StudioError.message("Select between 1 and 256 reference sources before building.")
        }
        let role = request.config.role
        if role == .audio {
            guard request.visualInputs.isEmpty, request.audioInput != nil else {
                throw StudioError.message("The Audio role requires an audio clip and cannot include visual files.")
            }
        } else if let required = role.requiredMediaKind {
            guard !request.visualInputs.isEmpty else {
                throw StudioError.message(
                    "Select at least one \(required.rawValue) sample for the \(role.shortLabel) role."
                )
            }
            guard request.visualInputs.allSatisfy({ $0.kind == required }) else {
                throw StudioError.message(
                    "The \(role.shortLabel) role accepts \(required.rawValue) references only."
                )
            }
        }
        if let audio = request.audioInput {
            let ext = audio.fileURL.pathExtension.lowercased()
            guard ReferenceAssetPaths.supportedAudioExtensions.contains(ext) else {
                throw StudioError.message(
                    "Unsupported audio format ‘.\(ext)’. Choose WAV, FLAC, MP3, M4A or OGG."
                )
            }
        }
    }

    func buildReferenceAsset(
        _ request: ReferenceAssetBuildRequest,
        in projectDirectory: URL,
        progress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetBuildOutcome {
        try Self.validateReferenceAssetRequest(request)
        guard let agent, hasRunningPod else {
            throw StudioError.message(referenceAssetUnavailableReason ?? "Rent a cloud GPU before building.")
        }
        try await requireServices(referenceAssetServices, from: agent)
        if let reason = referenceAssetUnavailableReason { throw StudioError.message(reason) }
        isBusy = true
        beginAppWork()
        defer {
            isBusy = false
            endAppWork()
        }
        let runID = "refasset-" + UUID().uuidString.prefix(12).lowercased()
        let manifest = try await stageReferenceAssetUploads(
            request: request,
            runID: runID,
            agent: agent,
            progress: progress
        )
        try await startAndWaitReferenceAssetService(
            runID: runID,
            manifest: manifest,
            agent: agent,
            progress: progress
        )
        return try await downloadReferenceAssetOutputs(
            runID: runID,
            slug: request.slug,
            projectDirectory: projectDirectory,
            agent: agent,
            progress: progress
        )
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
                filename: stagedName,
                kind: input.kind,
                maskFilename: stagedMask,
                originalName: input.sampleID
            ))
        }

        if let audio = request.audioInput {
            try Task.checkCancellation()
            uploadedIndex += 1
            let ext = audio.fileURL.pathExtension.lowercased()
            let stagedName = "a0001.\(ext)"
            let size = try Int64(audio.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            progress("Uploading voice reference \(audio.sampleID) (\(uploadedIndex) of \(totalItems))…")
            try await agent.upload(name: runID, fileName: stagedName, from: audio.fileURL, size: size)
            manifestSources.append(ReferenceAssetManifestSource(
                filename: stagedName,
                kind: .audio,
                maskFilename: nil,
                originalName: audio.sampleID
            ))
        }

        let manifest = ReferenceAssetManifest(
            slug: request.slug,
            name: request.name,
            trigger: request.trigger,
            role: request.config.role,
            conceptType: request.config.role.refModConceptType,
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

    private func uploadManifest(
        _ manifest: ReferenceAssetManifest,
        runID: String,
        agent: any PodAgent
    ) async throws {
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
        progress: @escaping @MainActor (String) -> Void
    ) async throws {
        let plan = try await agent.plan()
        try await prepareCaptionServerForTraining(agent, plan: plan)
        let params = try await paramsWithFreshHubToken(
            ["run_id": .string(runID), "upload": .string(runID)],
            service: Self.referenceAssetServiceName,
            agent: agent
        )
        try await agent.start(
            Self.referenceAssetServiceName,
            gpus: [plan.train?.gpus.first ?? 0],
            params: params
        )
        progress(
            "Encoding \(manifest.name) on the cloud GPU. "
                + "First run downloads the ~5.2 GB MiniMax H3 Video VAE to pod storage."
        )
        do {
            try await waitForService(Self.referenceAssetServiceName) {
                guard let log = try? await agent.runLog(runID: runID),
                      let state = ReferenceAssetBuildProgress.parse(log: log) else { return }
                progress(state.text)
            }
        } catch is CancellationError {
            try? await agent.stop(Self.referenceAssetServiceName)
            throw CancellationError()
        } catch {
            if let log = try? await agent.runLog(runID: runID),
               let detail = ReferenceAssetBuildProgress.errorMessage(log: log) {
                throw StudioError.message("Reference asset build failed: \(detail)")
            }
            throw error
        }
    }

    private func downloadReferenceAssetOutputs(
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
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        var downloaded: [String] = []
        for (index, file) in files.enumerated() {
            try Task.checkCancellation()
            progress("Downloading \(file.path) (\(index + 1) of \(files.count))…")
            try await download(file, runID: runID, into: destination, agent: agent)
            downloaded.append(file.path)
        }
        let receiptURL = destination.appendingPathComponent("receipt.json")
        guard FileManager.default.fileExists(atPath: receiptURL.path) else {
            throw StudioError.message("Reference asset build \(runID) did not produce receipt.json.")
        }
        let receiptData = try Data(contentsOf: receiptURL)
        let receipt = try JSONDecoder().decode(ReferenceAssetReceipt.self, from: receiptData)
        return ReferenceAssetBuildOutcome(
            buildID: runID,
            slug: slug,
            relativeDirectory: ReferenceAssetPaths.relativeBuildDirectory(slug: slug, buildID: runID),
            outputDirectory: destination,
            receipt: receipt,
            downloadedPaths: downloaded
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

    func draftReferenceDescription(
        concept: Concept,
        role: RefPackRole,
        sampleURLs: [URL],
        apply: @escaping @MainActor (String) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        perform("Drafting reference description…") {
            do {
                let assistant = try StudioAssistant(endpoint: self.endpoint(), demo: self.demoMode)
                let drafted = try await assistant.draftReferenceDescription(
                    concept: concept,
                    role: role,
                    sampleURLs: sampleURLs
                )
                apply(drafted)
                self.message = "Reference description drafted. Review and edit before building."
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                onFailure(Self.describe(error))
                self.message = ""
            }
        }
    }

    func buildReferenceAsset(
        for concept: Concept,
        config: ConceptReferenceConfig,
        onProgress: @escaping @MainActor (String) -> Void,
        onSuccess: @escaping @MainActor (BuiltReferenceAsset) -> Void,
        onFailure: @escaping @MainActor (String) -> Void
    ) {
        guard let project else {
            onFailure("Open a project before building a reference asset.")
            return
        }
        let slug = ReferenceAssetSlug.sanitize(concept.trigger)
        let masks = ReferenceMaskAudit.validMasks(for: project.images, in: project.directory)
        let visualInputs: [ReferenceAssetBuildInput] = config.selectedMediaNames.compactMap { name in
            guard let image = project.images.first(where: { $0.id == name }) else { return nil }
            let kind: RefPackMediaKind = Sources.isVideo(Sources.suffix(of: image.id)) ? .video : .image
            return ReferenceAssetBuildInput(
                sampleID: image.id,
                fileURL: image.url,
                kind: kind,
                maskURL: masks[image.id]
            )
        }
        let audioInput = config.voiceClipURL(in: project.directory).map { url in
            ReferenceAssetBuildInput(sampleID: url.lastPathComponent, fileURL: url, kind: .audio)
        }
        let request = ReferenceAssetBuildRequest(
            slug: slug,
            name: concept.trigger,
            trigger: concept.trigger,
            config: config,
            visualInputs: visualInputs,
            audioInput: audioInput
        )
        perform("Building reference asset for \(concept.trigger)…") {
            do {
                let outcome = try await self.gpu.buildReferenceAsset(request, in: project.directory) { line in
                    self.message = line
                    onProgress(line)
                }
                let built = BuiltReferenceAsset(
                    buildID: outcome.buildID,
                    slug: outcome.slug,
                    trigger: concept.trigger,
                    relativeDirectory: outcome.relativeDirectory,
                    receipt: outcome.receipt,
                    createdAt: Date()
                )
                self.updateProjectState { state in
                    state.referenceConfigs[concept.trigger] = config
                    state.builtReferenceAssets.append(built)
                }
                self.message = "Built reference asset \(built.slug)."
                onSuccess(built)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                onFailure(Self.describe(error))
                self.message = ""
            }
        }
    }
}
