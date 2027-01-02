import ConceptCore
import Foundation
import ShotsMedia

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
            visualInputs = selected.map { image in
                let kind: RefPackMediaKind = Sources.isVideo(Sources.suffix(of: image.id)) ? .video : .image
                return ReferenceAssetBuildInput(sampleID: image.id, fileURL: image.url, kind: kind)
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
    func writeRefPackDescription(
        name: String,
        role: RefPackRole,
        userNotes: String = "",
        sampleURLs: [URL],
        audioURL: URL? = nil,
        traitsHint: [String] = [],
        apply: @escaping @MainActor (String) -> Void,
        onFailure: @escaping @MainActor (String) -> Void,
        onCancelled: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        let film = filmInHand
        let started = perform("Writing RefPack text…") {
            var settled = false
            defer { if !settled { onCancelled() } }
            do {
                let assistant = try await self.referenceWriter(film: film)
                let drafted = try await assistant.writeRefPackDescription(
                    name: name, role: role, userNotes: userNotes, sampleURLs: sampleURLs,
                    audioURL: audioURL, traitsHint: traitsHint
                )
                settled = true
                apply(drafted)
                self.message = "RefPack text written."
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
    func draftReferenceDescription(
        concept: Concept,
        role: RefPackRole,
        sampleURLs: [URL],
        audioURL: URL? = nil,
        userNotes: String = "",
        apply: @escaping @MainActor (String) -> Void,
        onFailure: @escaping @MainActor (String) -> Void,
        onCancelled: @escaping @MainActor () -> Void = {}
    ) -> Task<Void, Never>? {
        writeRefPackDescription(
            name: concept.trigger, role: role, userNotes: userNotes, sampleURLs: sampleURLs,
            audioURL: audioURL, traitsHint: concept.traitsToLearn, apply: apply,
            onFailure: onFailure, onCancelled: onCancelled
        )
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
        let started = perform(
            "Building reference asset for \(request.name)…",
            usesPod: !gpu.canBuildReferenceServerless
        ) {
            var settled = false
            defer { if !settled { onCancelled() } }
            do {
                let built = try await self.makeReferenceAsset(
                    request, in: destination, approvedCuts: approvedCuts, onProgress: onProgress
                )
                settled = true
                self.message = "Built RefPack \(built.slug)."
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

    /// Builds a RefPack and keeps it in the film or training set. `job` is its name in Compute.
    func makeReferenceAsset(
        _ request: ReferenceAssetBuildRequest, in destination: URL, job: UUID = UUID(),
        approvedCuts: ApprovedCharacterCuts? = nil, onProgress: @escaping @MainActor (String) -> Void = { _ in }
    ) async throws -> BuiltReferenceAsset {
        let film = production?.directory == destination ? production : nil
        let initialAssetDescription = film?.assets.first { $0.slug == request.slug }?.description
        let prepared = try await prepareRefPackRequest(
            request, approvedCuts: approvedCuts, film: film, onProgress: onProgress
        )
        let buildID = GPUWorkspace.referenceBuildID()
        let folder = try ProjectReferenceSources.folder(for: prepared.slug, buildID: buildID, in: destination)
        var completed = false
        defer {
            let queued = compute.jobs.records.contains { $0.remoteID == buildID && $0.state == .waiting }
            if !completed, !queued { try? FileManager.default.removeItem(at: folder) }
        }
        let staged = try await stageReferenceSources(
            prepared, approvedCuts: approvedCuts, priorAssetDescription: initialAssetDescription, in: folder
        )
        var recorded: BuiltReferenceAsset?
        let outcome = try await gpu.buildReferenceAsset(
            staged, in: destination, runID: buildID, job: job,
            record: { recorded = self.recordBuiltReferenceAsset($0, request: staged, in: destination) },
            progress: { self.message = $0; onProgress($0) }
        )
        completed = true
        return recorded ?? BuiltReferenceAsset(
            buildID: outcome.buildID, slug: outcome.slug, trigger: prepared.trigger ?? "",
            relativeDirectory: outcome.relativeDirectory, receipt: outcome.receipt, createdAt: Date()
        )
    }

    /// Text that is already there goes into the pack exactly as it stands. Only an empty description is written here.
    private func prepareRefPackRequest(
        _ request: ReferenceAssetBuildRequest,
        approvedCuts: ApprovedCharacterCuts?,
        film: ProductionProject?,
        onProgress: @escaping @MainActor (String) -> Void
    ) async throws -> ReferenceAssetBuildRequest {
        var resolved = request
        try GPUWorkspace.validateReferenceAssetRequest(resolved)
        guard resolved.config.referenceDescription.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return resolved
        }
        let writing = "Writing RefPack text with captioner…"
        message = writing
        onProgress(writing)
        let mediaURLs = resolved.visualInputs.map { approvedCuts?.files[$0.fileURL] ?? $0.fileURL }
        do {
            let assistant = try await referenceWriter(film: film)
            resolved.config.referenceDescription = try await assistant.writeRefPackDescription(
                name: resolved.name,
                role: resolved.config.role,
                sampleURLs: mediaURLs,
                audioURL: resolved.audioInput?.fileURL
            )
        } catch where MediaInput.isUnsupportedMediaError(error) {
            // Never fabricate prose when the chosen endpoint cannot inspect this media type.
            let notice = "The captioner can’t read this kind of file. Building without RefPack text."
            message = notice
            onProgress(notice)
        } catch FilmNotSent.declined {
            let notice = "This film isn’t sent to AI labs. Building without RefPack text."
            message = notice
            onProgress(notice)
        }
        return resolved
    }

    private func referenceWriter(film: ProductionProject?) async throws -> StudioAssistant {
        let endpoint = try endpoint(for: .describeReference)
        try await requireFilmMayGo(to: model(for: .describeReference).account, film: film)
        return StudioAssistant(endpoint: endpoint, demo: demoMode)
    }

    private func stageReferenceSources(
        _ request: ReferenceAssetBuildRequest,
        approvedCuts: ApprovedCharacterCuts?,
        priorAssetDescription: String?,
        in folder: URL
    ) async throws -> ReferenceAssetBuildRequest {
        let copying = Task.detached(priority: .userInitiated) {
            try ProjectReferenceSources.store(request, approvedCuts: approvedCuts, in: folder)
        }
        var staged = try await withTaskCancellationHandler {
            try await copying.value
        } onCancel: {
            copying.cancel()
        }
        try Task.checkCancellation()
        staged.priorAssetDescription = priorAssetDescription
        return staged
    }

    private func recordBuiltReferenceAsset(
        _ outcome: ReferenceAssetBuildOutcome,
        request: ReferenceAssetBuildRequest,
        in destination: URL
    ) -> BuiltReferenceAsset {
        let built = BuiltReferenceAsset(
            buildID: outcome.buildID, slug: outcome.slug, trigger: request.trigger ?? "",
            relativeDirectory: outcome.relativeDirectory, receipt: outcome.receipt, createdAt: Date()
        )
        if let trigger = request.trigger, project?.directory == destination {
            updateProjectState { state in
                state.referenceConfigs[trigger] = request.config
                state.builtReferenceAssets.append(built)
            }
        }
        syncProductionAssetDescription(
            from: outcome,
            expectedPreviousDescription: request.priorAssetDescription,
            in: destination
        )
        return built
    }

    func syncProductionAssetDescription(
        from outcome: ReferenceAssetBuildOutcome,
        expectedPreviousDescription: String?,
        in origin: URL
    ) {
        let builtDescription = outcome.receipt.description.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !builtDescription.isEmpty else { return }
        let targetPath = origin.standardizedFileURL
        if var production, production.directory.standardizedFileURL == targetPath,
           var asset = production.assets.first(where: { $0.slug == outcome.slug }),
           expectedPreviousDescription == nil || asset.description == expectedPreviousDescription {
            asset.description = builtDescription
            try? production.storeAsset(asset)
            self.production = production
            return
        }
        guard (try? ProjectFolderKind.identify(at: origin)) == .production,
              var diskProduction = try? ProductionProject.open(at: origin),
              var asset = diskProduction.assets.first(where: { $0.slug == outcome.slug }),
              expectedPreviousDescription == nil || asset.description == expectedPreviousDescription else { return }
        asset.description = builtDescription
        try? diskProduction.storeAsset(asset)
    }
}
