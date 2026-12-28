import ConceptCore
import Foundation

extension StudioSession {
    private func ensurePublishIsCurrent(_ id: UUID, projectDirectory: URL) throws {
        try Task.checkCancellation()
        guard activePublishID == id,
              project?.directory.standardizedFileURL == projectDirectory.standardizedFileURL else {
            throw CancellationError()
        }
    }

    /// Holds both existing project work slots only while the immutable input files are copied.
    /// The GPU operation continues after these slots settle, so captioning can run during training.
    func captureTrainingInputs() async throws -> LocalTrainingDataset {
        guard canPrepareTraining, let folder = project?.directory else {
            throw StudioError
                .message("Finish the current project edit or caption run before preparing training inputs.")
        }
        if busy {
            editing = true
            editTitle = "Capturing saved training inputs"
            defer { editing = false }
            return try await LocalTrainingDataset.prepare(projectFolder: folder)
        }
        var captured: LocalTrainingDataset?
        let started = perform("Capturing saved training inputs…") {
            guard !self.editing else { throw StudioError.message("A caption edit is still being saved. Try again.") }
            self.editing = true
            self.editTitle = "Capturing saved training inputs"
            defer { self.editing = false }
            captured = try await LocalTrainingDataset.prepare(projectFolder: folder)
        }
        guard started, let work = task else { throw StudioError.message("Training input capture could not start.") }
        await withTaskCancellationHandler {
            await work.value
        } onCancel: { work.cancel() }
        if Task.isCancelled {
            captured?.remove()
            throw CancellationError()
        }
        guard let captured else { throw StudioError.message(errorMessage ?? "Training inputs could not be captured.") }
        return captured
    }

    /// The project's own captioner, for the regularisation images a run draws: its endpoint, skill and profile, and
    /// the class nouns of the subjects. The captioner is never given a trigger.
    func regularizationCaptioning(classNouns: [String]) throws -> RegularizationCaptioning {
        guard let project else {
            throw StudioError.message("Open the project whose captioner should describe the regularisation images.")
        }
        let skill = try selectedSkill()
        let row = gpu.exactModelRow
        let profile = project.job.profile == row?.captions.videoProfile
            ? (row?.captions.imageProfile ?? project.job.profile) : project.job.profile
        let captioner = try RegularizationCaptioner(
            captioner: endpoint(), skill: skill, profile: profile,
            profileText: skill.profile(profile, relativeTo: project.job.directory),
            classNouns: classNouns
        )
        return RegularizationCaptioning(
            captioner: captioner, usesPodCaptionServer: usingPodCaptioner && endpointKind == "vllm"
        )
    }

    func preparePublishing() {
        guard !demoMode else { return }
        do {
            let hub = try huggingFace.storedTokenConfiguration()
            gpu.hubToken = hub.manualToken
            gpu.hubOAuthToken = hub.oauthToken
        } catch { errorMessage = Self.describe(error) }
    }

    /// The revision Publish produced: the project's record of it, and the revision the next run trains on.
    func recordPublishedRevision(_ revision: String) {
        gpu.datasetRevision = revision
        updateProjectState { $0.datasetRevision = revision }
    }

    func publish() {
        let publishID = UUID()
        perform("Preparing your training dataset…") {
            self.activePublishID = publishID
            // A rented computer waiting for this dataset is not idle.
            self.gpu.beginAppWork()
            defer {
                self.gpu.endAppWork()
                if self.activePublishID == publishID { self.activePublishID = nil }
            }
            // Captured before any check can throw, so a refusal is reported rather than read as a switch.
            let publishingDirectory = self.project?.directory.standardizedFileURL
            do {
                guard let project = self.project, !project.images.isEmpty else {
                    throw StudioError.message("Import images or clips before publishing your dataset.")
                }
                guard !project.job.concepts.isEmpty else {
                    throw StudioError.message("Add a concept before preparing data for training.")
                }
                try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                try project.save()
                if self.demoMode {
                    let operations = try await ProjectPublisher.operations(for: project, state: self.projectState)
                    for index in operations.indices {
                        try await Task.sleep(for: .milliseconds(50))
                        try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                        self.completed = index + 1
                    }
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    // A stand-in revision, so the demo's training plan and to-do list read it as published.
                    self.recordPublishedRevision("demo")
                    self.message = "Demo dataset prepared: photos, captions, response records and job file. "
                        + "No upload or money spent."
                } else if self.gpu.usesLocalDataset {
                    let snapshot = try await LocalTrainingDataset.prepare(projectFolder: project.directory)
                    defer { snapshot.remove() }
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    self.completed = snapshot.files.count
                    self.message = "Training data checked. No Hugging Face account is needed. "
                        + "Start training to upload these included targets directly to your cloud GPU."
                } else {
                    _ = try await self.huggingFace.accessToken()
                    let client = self.hubClient()
                    let repo = try RepoID(self.repoID)
                    try await client.createRepo(repo, private: self.privateDataset)
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    let remotePaths = try await Set(client.listFiles(repo: repo).map(\.path))
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    let previousRows = try await remotePaths.contains(ImageFolderMetadata.fileName)
                        ? ImageFolderMetadata
                        .parse(client.download(repo: repo, path: ImageFolderMetadata.fileName)) : []
                    let operations = try await ProjectPublisher.operations(
                        for: project, state: self.projectState, previousRows: previousRows, remotePaths: remotePaths
                    )
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    let commit = try await client.commit(
                        repo: repo,
                        operations: operations,
                        message: "Publish ConceptStudio project"
                    ) { progress in
                        let value = "\(progress.phase.rawValue): \(progress.path ?? "dataset")"
                        Task { @MainActor [weak session = self] in
                            session?.receivePublishProgress(value, id: publishID, projectDirectory: project.directory)
                        }
                    }
                    try self.ensurePublishIsCurrent(publishID, projectDirectory: project.directory)
                    self.message = "Dataset published. " + commit.commitURL
                    self.recordPublishedRevision(commit.commitOID)
                }
                self.rememberChoices()
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard !Task.isCancelled, self.activePublishID == publishID,
                      self.project?.directory.standardizedFileURL == publishingDirectory else {
                    throw CancellationError()
                }
                self.message = "Dataset publication failed. " + Self.describe(error)
                throw error
            }
        }
    }
}
