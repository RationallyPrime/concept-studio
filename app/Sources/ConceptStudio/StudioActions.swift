import AppKit
import ConceptCore
import PhotosUI
import SwiftUI

@MainActor
extension StudioSession {
    func usePodCaptionServer() {
        perform("Starting your cloud GPU's caption server…") {
            guard await self.gpu.startCaptioning(), let url = self.gpu.captionEndpoint else {
                throw StudioError.message(self.gpu.message)
            }
            self.requestBaseURL = url.absoluteString
            self.usingPodCaptioner = true
            self.endpointKind = "vllm"
            self.startOnOurCaptionModel()
            self.step = .captioning
            self.message = "Caption server ready. Caption first; training will free the same GPU when you start it."
        }
    }

    var references: [String: URL] {
        guard let project else { return [:] }
        return Dictionary(uniqueKeysWithValues: project.job.concepts.compactMap { concept in
            let url = project.referenceURL(for: concept.trigger)
            return FileManager.default.fileExists(atPath: url.path) ? (concept.trigger, url) : nil
        })
    }

    func chooseReference(trigger: String, from source: URL) {
        guard !busy, !editing, let project else { return }
        do {
            let accessed = source.startAccessingSecurityScopedResource()
            defer { if accessed { source.stopAccessingSecurityScopedResource() } }
            guard let image = NSImage(contentsOf: source), let tiff = image.tiffRepresentation,
                  let bitmap = NSBitmapImageRep(data: tiff), let data = bitmap.representation(
                      using: .png,
                      properties: [:]
                  )
            else { throw StudioError.message("Choose a readable image showing the person, object or character.") }
            let target = project.referenceURL(for: trigger)
            try FileManager.default.createDirectory(
                at: target.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try AtomicFile.write(data, to: target)
            PhotoThumbnails.removeAll()
            referenceRevision += 1
            invalidateFaceRecognition(referencesChanged: true)
            inspectReferenceFaces()
            mappingProposals = [:]
            mappingDescriptions = [:]
            message = "Reference saved. Suggestions always need your confirmation."
        } catch { errorMessage = Self.describe(error) }
    }

    func importDroppedMedia(_ urls: [URL]) {
        guard !urls.isEmpty, !busy, !demoMode, let directory = project?.directory else { return }
        perform("Importing dropped images and clips…") {
            let accessed = urls.filter { $0.startAccessingSecurityScopedResource() }
            defer {
                for url in accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let (files, ignoredCount) = try await StudioProject.droppedFiles(urls)
            guard !files.isEmpty else {
                throw StudioError.message("No supported images or clips were found in the dropped items.")
            }
            try await self.importLocalFiles(files, into: directory)
            self.selectedImageID = self.project?.images.first?.id
            self.startImageAnalysis()
            let noun = files.count == 1 ? "image or clip" : "images or clips"
            let ignoredNoun = ignoredCount == 1 ? "item was" : "items were"
            let ignoredNote = ignoredCount > 0 ? " \(ignoredCount) unsupported \(ignoredNoun) ignored." : ""
            self.message = "Imported \(files.count) \(noun)." + ignoredNote
        }
    }

    func importPhotos(_ items: [PhotosPickerItem]) {
        guard !items.isEmpty else { return }
        importPhotoLoaders(items.map { item in
            { try await item.loadTransferable(type: PickedPhoto.self) }
        })
    }

    func importPhotoLibraryAssets(
        _ assets: [PhotoLibraryAsset],
        albumTitle: String?,
        using client: any PhotoLibraryClient
    ) {
        guard !assets.isEmpty, !demoMode else { return }
        importPhotoLoaders(
            assets.map { asset in { try await client.exportAsset(asset) } },
            origin: PhotoImportOrigin.label(albumTitle: albumTitle)
        )
    }

    func importPhotoLoaders(
        _ loaders: [@MainActor () async throws -> PickedPhoto?],
        origin: String = "Apple Photos"
    ) {
        guard !loaders.isEmpty, let project else { return }
        let directory = project.directory
        let initialCount = project.images.count
        perform("Importing 1 of \(loaders.count) from Apple Photos…") {
            defer {
                if let current = self.project, current.directory == directory, current.images.count > initialCount {
                    self.selectedImageID = current.images.first?.id
                    self.startImageAnalysis()
                }
            }
            self.message = try await self.runPhotoImportBatch(loaders, origin: origin).message
        }
    }

    func runPhotoImportBatch(
        _ loaders: [@MainActor () async throws -> PickedPhoto?],
        origin: String = "Apple Photos"
    ) async throws -> PhotoImportSummary {
        var summary = PhotoImportSummary()
        guard let directory = project?.directory else { return summary }
        for (offset, load) in loaders.enumerated() {
            try Task.checkCancellation()
            message = "Importing \(offset + 1) of \(loaders.count) from Apple Photos…"
            let picked: PickedPhoto
            let media: (name: String, content: ImportContent)
            do {
                guard let item = try await load() else {
                    try Task.checkCancellation()
                    summary.skipped += 1
                    completed += 1
                    continue
                }
                picked = item
                media = try await item.prepareForImport()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                summary.skipped += 1
                completed += 1
                continue
            }
            try Task.checkCancellation()
            guard project?.directory == directory else { throw CancellationError() }
            if project?.images.contains(where: { $0.id == media.name }) == true {
                summary.already += 1
            } else {
                do {
                    // The transfer owns its temporary video until the project has copied it.
                    _ = try withExtendedLifetime(picked) {
                        try project?.importMedia(media.content, name: media.name, origin: origin)
                    }
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    throw StudioError.message(
                        "\(summary.message) Could not save “\(media.name)” to the project. \(Self.describe(error))"
                    )
                }
                summary.added += 1
            }
            completed += 1
        }
        return summary
    }

    func importHub(_ input: String, subfolder: String = "") {
        do {
            try importHub(HubDatasetLocation(input, subfolder: subfolder))
        } catch { errorMessage = Self.describe(error) }
    }

    func importHub(_ location: HubDatasetLocation) {
        perform("Downloading dataset images and clips…") {
            try await self.downloadHub(location)
        }
    }

    func downloadHub(_ location: HubDatasetLocation) async throws {
        guard !demoMode else {
            message = "Demo dataset imported locally. No Hub connection was used."
            return
        }
        let client = hubClient()
        let source = try await HubFolderSource.open(
            client: client, repo: location.repo, revision: location.revision, subfolder: location.subfolder
        )
        guard !source.files.isEmpty else {
            throw StudioError.message("No images or clips were found in this dataset folder. Choose another folder.")
        }
        for try await sample in source.samples() {
            try Task.checkCancellation()
            guard let name = try project?.importData(
                sample.data, name: sample.sampleID, origin: "Hugging Face · \(location.repo)"
            ), let project else { return }
            if let row = source.rows.first(where: { $0.fileName == sample.sampleID }),
               row.record != nil || row.caption != nil {
                var record = row.record ?? ResponseRecord(
                    sampleID: name,
                    status: .written,
                    skill: project.skillName,
                    profile: project.job.profile,
                    captioner: ModelNames(requested: ProjectImage.importedCaptioner),
                    critic: nil
                )
                record.sampleID = name
                try await SidecarSink(directory: project.imagesDirectory)
                    .write(name, caption: row.caption, record: record)
                if let index = self.project?.images.firstIndex(where: { $0.id == name }) {
                    self.project?.images[index].caption = row.caption ?? ""
                    self.project?.images[index].isFinal = record.isHumanFinal
                    self.project?.images[index].isImported = ProjectImage.isImported(record)
                }
            }
            completed += 1
        }
        selectedImageID = project?.images.first?.id
        startImageAnalysis()
        message = "Dataset downloaded. Confirm its subject mapping before captioning."
            + (unprotectedImportedCount > 0
                ? " Imported captions are not protected yet; protect them before re-captioning." : "")
    }

    var unprotectedImportedCount: Int {
        project?.images.count(where: { $0.isImported && !$0.isFinal && !$0.caption.isBlank }) ?? 0
    }

    func protectImportedCaptions() {
        guard let project else { return }
        let targets = project.images.filter { image in
            image.isImported && !image.isFinal && !image.caption.isBlank && !runPendingIDs.contains(image.id)
        }
        guard !targets.isEmpty else {
            message = runPendingIDs.isEmpty
                ? "Every imported caption is already protected."
                : "The remaining imported captions are part of the current run. Try again when it finishes."
            return
        }
        perform("Protecting imported captions…", gate: .edit) {
            for image in targets {
                try Task.checkCancellation()
                try await StudioProject.writeCaption(
                    id: image.id, text: image.caption, final: true, imagesDirectory: project.imagesDirectory,
                    skill: project.skillName, profile: project.job.profile, basedOn: image.savedCaption.version
                )
                self.project?.applySavedCaption(id: image.id, text: image.caption, final: true)
            }
            self.message = "\(targets.count) imported captions are now final. Model runs will skip them."
        }
    }

    func datasetCritique() {
        perform("Reviewing the training data…") {
            guard let project = self.project else { return }
            let assistant = try StudioAssistant(endpoint: self.endpoint(for: .datasetAdvice), demo: self.demoMode)
            self.datasetAdvice = try await assistant.critique(project, warnings: self.analyses) { done, _ in
                self.message = StudioAssistant.critiqueProgress(done: done, total: project.images.count)
            }
            self.message = "Dataset advice ready. Review it before spending on training."
        }
    }

    func draftBoundary(
        description: String,
        apply: @escaping @MainActor (BoundaryDraft) -> Bool,
        onFailure: (@MainActor (String) -> Void)? = nil
    ) {
        perform("Drafting your learning boundary…") {
            do {
                let assistant = try StudioAssistant(endpoint: self.endpoint(for: .draftBoundary), demo: self.demoMode)
                let draft = try await assistant.draftBoundary(description)
                self.message = apply(draft) ? "Draft ready. Check what should be learned, then save your decision." : ""
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let onFailure {
                    onFailure(Self.describe(error))
                    self.message = ""
                } else {
                    throw error
                }
            }
        }
    }

    func saveConcept(_ concept: Concept, replacing oldTrigger: String?) throws {
        guard var project else { return }
        let oldConcept = oldTrigger.flatMap { project.job.concept(for: $0) }
        if let oldTrigger, let index = project.job.concepts.firstIndex(where: { $0.trigger == oldTrigger }) {
            project.job.concepts[index] = concept
            if oldTrigger != concept.trigger {
                for (id, oldMapping) in project.job.samples {
                    guard var mapping = oldMapping else { continue }
                    if let locator = mapping[oldTrigger] {
                        mapping[oldTrigger] = nil; mapping[concept.trigger] = locator
                    }
                    try project.job.setMapping(mapping, for: id)
                }
                let oldReference = project.referenceURL(for: oldTrigger)
                if FileManager.default.fileExists(atPath: oldReference.path) {
                    try FileManager.default.moveItem(at: oldReference, to: project.referenceURL(for: concept.trigger))
                }
            }
        } else { project.job.concepts.append(concept) }
        if let oldConcept, oldConcept.targetConcept != concept.targetConcept {
            for image in project.allMedia {
                guard var mapping = project.job.mapping(for: image.id) else { continue }
                let changedAssignment = mapping[concept.trigger] != nil && concept.targetConcept.requiresLocator
                mapping[concept.trigger] = nil
                try project.job.setMapping(changedAssignment || mapping.isEmpty ? nil : mapping, for: image.id)
            }
        } else if oldConcept == nil, concept.targetConcept.requiresLocator {
            for image in project.allMedia {
                try project.job.setMapping(nil, for: image.id)
            }
        }
        for image in project.images {
            try project.job.setMapping(
                project.job.mappingIncludingWholeTargets(project.job.mapping(for: image.id)), for: image.id
            )
        }
        project.job = try Job(json: project.job.jsonValue)
        try project.save()
        self.project = project
        if oldConcept != concept {
            mappingProposals = [:]
            mappingUndo = []
        }
        message = project.job.requiresLocatorMapping
            ? "Concept saved. Review its assignments on Mapping before captioning."
            : "Concept saved and assigned to every included image or clip."
        if oldConcept != nil, oldConcept != concept, project.images.contains(where: { !$0.caption.isEmpty }) {
            message += " Existing captions retain their text; review or re-caption them for the changed concept."
        }
    }

    func confirmConcepts() {
        guard !busy, !editing, let project else { return }
        guard !project.job.concepts.isEmpty else {
            errorMessage = "Add a concept before continuing to Mapping or Captioning."
            return
        }
        do {
            try project.save()
            message = project.job.requiresLocatorMapping
                ? "Concepts saved. Confirm their locations in the training samples."
                : "Concepts saved. Whole-target assignments are ready for captioning."
            next()
        } catch { errorMessage = Self.describe(error) }
    }

    func confirmMapping(id: String, mapping: Job.Mapping) {
        do {
            guard var project else { return }
            let previous = project.job.mapping(for: id)
            let confirmed = project.job.mappingIncludingWholeTargets(mapping)
            try project.job.setMapping(confirmed, for: id)
            try project.save()
            self.project = project
            mappingProposals[id] = nil
            updateProjectState { $0.notSure[id] = nil }
            if previous != confirmed {
                mappingUndo.append(MappingUndo(snapshots: [MappingSnapshot(sampleID: id, mapping: previous)]))
            }
            message = "Mapping confirmed and saved."
        } catch { errorMessage = Self.describe(error) }
    }

    func acceptMappingSuggestions(except held: Set<String> = []) {
        guard !busy, !editing, var project else { return }
        let ids = validMappingSuggestionIDs.filter { !held.contains($0) }
        guard !ids.isEmpty else {
            message = "There are no unconfirmed, valid suggestions to accept."
            return
        }
        let snapshots = ids.compactMap { id -> MappingSnapshot? in
            guard mappingProposals[id] != nil else { return nil }
            return MappingSnapshot(sampleID: id, mapping: project.job.mapping(for: id))
        }
        do {
            for id in ids {
                guard let proposal = mappingProposals[id] else { continue }
                try project.job.setMapping(project.job.mappingIncludingWholeTargets(proposal), for: id)
            }
            try project.save()
            self.project = project
            mappingUndo.append(MappingUndo(snapshots: snapshots))
            message = (snapshots.count == 1 ? "1 suggestion accepted." : "\(snapshots.count) suggestions accepted.")
                + " Review the assignments; Undo restores them."
        } catch { errorMessage = Self.describe(error) }
    }

    func unconfirmMapping(id: String) {
        guard var project, let previous = project.job.mapping(for: id) else { return }
        do {
            try project.job.setMapping(nil, for: id)
            try project.save()
            self.project = project
            mappingUndo.append(MappingUndo(snapshots: [MappingSnapshot(sampleID: id, mapping: previous)]))
            message = "Mapping cleared. Undo can restore it."
        } catch { errorMessage = Self.describe(error) }
    }

    func undoMappingChange() {
        guard let change = mappingUndo.last, var project else { return }
        do {
            for snapshot in change.snapshots {
                try project.job.setMapping(snapshot.mapping, for: snapshot.sampleID)
            }
            try project.save()
            self.project = project
            mappingUndo.removeLast()
            message = "Last mapping change undone."
        } catch { errorMessage = Self.describe(error) }
    }

    func proposeMappings() {
        perform("Requesting concept assignments…") {
            try await self.requestMappingSuggestions()
        }
    }

    /// An empty entry records a completed comparison with no confident suggestion; job mappings stay human-owned.
    func receiveMappingSuggestions(_ proposals: [String: Job.Mapping], sampleIDs: [String]) {
        mappingProposals = Dictionary(uniqueKeysWithValues: sampleIDs.map { ($0, proposals[$0] ?? [:]) })
    }

    func caption(only: Set<String>? = nil, overwrite: Bool = false, keepUndo: Bool = false) {
        guard let currentProject = project else { return }
        guard !currentProject.job.concepts.isEmpty else {
            errorMessage = "Add a concept before writing captions."
            step = .concepts
            return
        }
        let pending = (only ?? Set(project?.images.map(\.id) ?? [])).subtracting(projectState.notSure.keys)
        let started = perform("Writing captions…", reporting: .captioning) {
            defer { self.runPendingIDs = []; self.partialCaptions = [:] }
            guard var project = self.project else { return }
            try project.update(job: self.jobForCaptioning())
            self.project = project
            self.rememberChoices()
            let resolved = try self.endpoint()
            self.gpu.noteActivity()
            let critic = self.useCritic ? try self.endpoint(
                model: self.criticModel,
                kind: self.criticKind,
                account: self.reviewerAccount,
                settings: project.job.endpoints?.critic?.settings ?? [:],
                thinking: self.criticThinking,
                baseURL: self.criticTargetURL
            ) : nil
            let runner = try Runner(
                job: self.applyingTrainingAudioPolicy(to: project.job),
                captioner: resolved,
                critic: critic,
                skill: self.selectedSkill(),
                concurrency: self.concurrency,
                overwrite: overwrite
            )
            let source = try LocalFolderSource(directory: project.imagesDirectory)
            let sink = try SidecarSink(directory: project.imagesDirectory)
            let provider = self.demoMode ? nil : Provider(rawValue: self.endpointKind)
            var counts: [SampleStatus: Int] = [:]
            defer {
                self.telemetry.record(.captioningRun(
                    provider: provider, images: pending.count,
                    written: counts[.written, default: 0], failed: counts[.failed, default: 0], critic: critic != nil
                ))
            }
            _ = try await runner.run(
                source: source, sink: sink, only: pending,
                onPartialCaption: { id, text in await self.receivePartialCaption(id: id, text: text) },
                onOutcome: { @MainActor outcome in
                    counts[outcome.status, default: 0] += 1
                    self.receive(outcome, keepUndo: keepUndo)
                }
            )
            self.message = "Captioning finished. Review each caption against its image or clip."
        }
        // Set before the run starts, so an edit made right after starting already waits for its photo.
        if started { runPendingIDs = pending; partialCaptions = [:] }
    }

    func receivePartialCaption(id: String, text: String) {
        guard runPendingIDs.contains(id) else { return }
        if text.isEmpty { partialCaptions.removeValue(forKey: id) } else { partialCaptions[id] = text }
    }

    func receive(_ outcome: Outcome, keepUndo: Bool = false) {
        gpu.noteActivity()
        runPendingIDs.remove(outcome.sampleID)
        partialCaptions.removeValue(forKey: outcome.sampleID)
        if outcome.status == .written {
            if keepUndo, let image = project?.images.first(where: { $0.id == outcome.sampleID }),
               !image.caption.isBlank, image.caption != outcome.caption, !hasUnsavedCaption(for: image) {
                recaptionBackups[outcome.sampleID] = CaptionDraft(text: image.caption, isFinal: image.isFinal)
            } else {
                recaptionBackups[outcome.sampleID] = nil
            }
        }
        project?.apply(outcome)
        if outcome.status == .written, let project, project.mediaState.editedCaptions.contains(outcome.sampleID) {
            self.project?.mediaState.editedCaptions.remove(outcome.sampleID)
            try? self.project?.mediaState.save(in: project.directory)
        }
        completed += 1
        message = "\(completed) samples processed · \(outcome.sampleID): \(outcome.status.rawValue)"
    }

    func receivePublishProgress(_ value: String, id: UUID, projectDirectory: URL) {
        guard activePublishID == id,
              project?.directory.standardizedFileURL == projectDirectory.standardizedFileURL else { return }
        message = value
    }

    func saveCaption(id: String, text: String, final: Bool) {
        guard !runPendingIDs.contains(id) else {
            errorMessage = "\(id) is still being captioned by the current run. Your edit is kept as a draft; "
                + "save it after its new caption arrives, or cancel the run."
            return
        }
        perform("Saving caption…", gate: .edit) {
            guard !text.isBlank else {
                throw StudioError.message("Write a caption before saving or protecting it as final.")
            }
            guard let project = self.project else { return }
            let image = project.allMedia.first { $0.id == id }
            do {
                try await StudioProject.writeCaption(
                    id: id, text: text, final: final,
                    imagesDirectory: image?.url.deletingLastPathComponent() ?? project.imagesDirectory,
                    skill: project.skillName, profile: project.job.profile,
                    basedOn: self.captionBasis(for: id) ?? image?.savedCaption.version
                )
            } catch let refused as CaptionConflict {
                self.show(refused, draft: CaptionDraft(text: text, isFinal: final))
                return
            }
            self.project?.applySavedCaption(id: id, text: text, final: final)
            if final {
                self.project?.mediaState.editedCaptions.remove(id)
            } else {
                self.project?.mediaState.editedCaptions.insert(id)
            }
            try self.project?.mediaState.save(in: project.directory)
            self.clearSavedCaptionDraft(CaptionDraft(text: text, isFinal: final), for: id)
            self.message = final ? "Final caption saved. Model runs will skip it." : "Caption saved."
        }
    }

    func compare(id: String, model: String, kind: String) {
        perform("Requesting a comparison caption…") {
            guard let project = self.project else { return }
            let runner = try Runner(
                job: self.applyingTrainingAudioPolicy(to: project.job),
                captioner: self.endpoint(model: model, kind: kind),
                skill: self.selectedSkill(),
                overwrite: true
            )
            let result = try await runner.run(
                source: LocalFolderSource(directory: project.imagesDirectory),
                sink: ComparisonSink(),
                only: [id]
            )
            let outcome = result.outcomes.first
            self.comparison = outcome?.caption ?? outcome?.notes.joined(separator: "\n") ?? "No result."
            self.message = "Comparison ready. Your saved caption is unchanged."
        }
    }

    /// App-wide defaults for the next project: model choices and the pod setup. The dataset and
    /// training destinations are per project (`projectState`), never app-wide.
    func rememberChoices() {
        guard !demoMode else { return }
        preferences.set(openAIUsesChatGPT, forKey: SavedModelChoices.planKey)
        for (key, value) in [
            "vllmBaseURL": customBaseURL,
            "podImage": podImageName,
            "volumeID": volumeID,
            PodSSH.preferenceKey: sshPublicKey,
        ] {
            preferences.set(value, forKey: key)
        }
        preferences.removeObject(forKey: "hubRepo")
        rememberCaptionModel()
    }
}

extension String {
    var isBlank: Bool {
        trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}
