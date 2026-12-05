import ConceptCore
import Foundation

extension StudioSession {
    // MARK: Confirmations

    /// Ask the user and wait for the answer, through the window's one prompt (`ask(_:)`). A newer
    /// question replaces (and declines) an older one.
    func confirm(_ confirmation: StudioConfirmation) async -> Bool {
        switch confirmation {
        case .discardCaptionDrafts:
            await ask(.discardCaptionDrafts(warning: confirmation.message)) == .confirm
        case .stopAndClose:
            await ask(.stopWork(runningWork(for: .closeProject))) == .confirm
        }
    }

    /// Run `action` now when nothing needs confirming, otherwise after the user confirms.
    func whenConfirmed(_ confirmation: StudioConfirmation?, _ action: @escaping @MainActor () -> Void) {
        guard let confirmation else { return action() }
        Task { if await confirm(confirmation) { action() } }
    }

    var discardDraftsConfirmation: StudioConfirmation? {
        unsavedCaptionCount > 0 ? .discardCaptionDrafts(count: unsavedCaptionCount) : nil
    }

    // MARK: Startup and projects

    static func startupNeedsPodRecovery(_ data: Data?) -> Bool {
        guard let data, let saved = try? JSONDecoder().decode(SavedPod.self, from: data) else { return false }
        return saved.pod.isRunning
    }

    func restoreStartupComputer() {
        guard !startupRestored else { return }
        startupRestored = true
        guard !demoMode, Self.startupNeedsPodRecovery(preferences.data(forKey: "ConceptStudio.activePod"))
        else { return }
        do {
            // Restore the known running state before credentials can fail or Welcome actions can replace it.
            try gpu.configure(runpodKey: "", hubToken: "", imageName: podImageName)
        } catch {
            errorMessage = Self.describe(error)
            gpu.message = "A retained cloud GPU may still be billing. Add your RunPod key in Settings and stop it."
        }
        configureGPU()
    }

    func refuseWhileComputerBusy(_ reason: String, opensProject: Bool = false) -> Bool {
        // With no project open, a running cloud GPU that has never trained holds no project's work, so the first
        // project after launch may open beside it. A run it knows of could file its results in the wrong project.
        let idleBeforeAnyProject = opensProject && !hasOpenFolder && gpu.runID.isEmpty && !gpu.isTraining
        guard (gpu.hasRunningPod && !idleBeforeAnyProject) || gpu.isBusy else { return false }
        errorMessage = reason
        return true
    }

    func useDemo() {
        restoreStartupComputer()
        guard !refuseWhileComputerBusy("Stop the cloud GPU before switching to the demo.") else { return }
        whenConfirmed(discardDraftsConfirmation) {
            self.perform("Opening the offline demo…") {
                guard await self.confirmCockpitProjectReplacement(), await self.releaseProject() else { return }
                self.demoMode = true
                self.showChatGPTPlanNotice = false
                self.gpu = self.makeGPUWorkspace(demoMode: true)
                self.project = try await DemoProject.create(at: self.demoDirectory)
                if let project = self.project { self.loadShots(for: project) }
                self.gpu.projectFolder = self.project?.directory
                self.projectState = ProjectAppState(dataset: HubDestination(repo: "demo/concept-studio"))
                self.selectedImageID = self.project?.images.first?.id
                self.step = .images
                self.message = "Offline demo: synthetic photos, prepared captions and simulated services."
                self.startImageAnalysis()
            }
        }
    }

    func createProject(at url: URL, importing location: HubDatasetLocation? = nil, keepProduction: Bool = false) {
        guard !refuseWhileComputerBusy(
            "Finish the current cloud GPU action or Stop everything before changing projects.",
            opensProject: true
        ) else { return }
        whenConfirmed(discardDraftsConfirmation) {
            self.perform("Creating your project…") {
                // Validate before closing the current project or writing into the chosen folder.
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let existing = try ProjectAccess.existingProject(at: url)
                guard await self.confirmCockpitProjectReplacement() else { return }
                let opened: StudioProject = if existing {
                    try await StudioProject.open(at: url)
                } else {
                    try StudioProject.create(at: url)
                }
                guard await self.releaseProject(keepProduction: keepProduction) else { return }
                self.demoMode = false
                self.loadSavedChoices()
                if !self.gpu.hasRunningPod { self.gpu = self.makeGPUWorkspace(demoMode: false) }
                if !existing {
                    await self.loadConnectedCaptionChoices()
                    try Task.checkCancellation()
                }
                self.projectAccess = url
                _ = url.startAccessingSecurityScopedResource()
                self.project = opened
                self.loadShots(for: opened)
                self.gpu.projectFolder = opened.directory
                self.projectState = existing ? ProjectAppState.load(from: url) : ProjectAppState()
                self.rememberRecent(url)
                if existing { self.applyJobChoices(opened.job) }
                self.selectedImageID = opened.images.first?.id
                self.enterAdapter(at: url, resume: false)
                self.message = existing ? "Project opened."
                    : "Project created. Import the images or clips for your concept."
                if existing {
                    self.migrateOutsideSkill()
                    self.startImageAnalysis()
                }
                // An existing project is opened as-is, never silently appended to by New project.
                if let location, !existing { try await self.downloadHub(location) }
            }
        }
    }

    func openProject(url selected: URL, fromLibrary: Bool = false) {
        guard selected.isFileURL else {
            errorMessage = "Open a ConceptStudio project folder from your Mac."
            return
        }
        guard !refuseWhileComputerBusy(
            "Finish the current cloud GPU action or Stop everything before changing projects.",
            opensProject: true
        ) else { return }
        whenConfirmed(discardDraftsConfirmation) {
            self.perform("Opening your project…") {
                // Invalid external opens must leave the current project and its work intact.
                let accessed = selected.startAccessingSecurityScopedResource()
                defer { if accessed { selected.stopAccessingSecurityScopedResource() } }
                switch try ProjectFolderKind.identify(at: selected) {
                case .production:
                    guard self.flushShots() else { return }
                    let production = try ProductionProject.open(at: selected)
                    guard await self.confirmCockpitProjectReplacement(), await self.releaseProject() else { return }
                    self.enterProduction(production)
                    return
                case .adapter: break
                case nil:
                    throw StudioError.message("Open a project folder containing job.yaml or production.json.")
                }
                let opened = try await StudioProject.open(at: selected)
                guard await self.confirmCockpitProjectReplacement(),
                      await self.releaseProject(keepProduction: fromLibrary) else { return }
                self.demoMode = false
                self.loadSavedChoices()
                if !self.gpu.hasRunningPod { self.gpu = self.makeGPUWorkspace(demoMode: false) }
                self.projectAccess = selected
                _ = selected.startAccessingSecurityScopedResource()
                self.project = opened
                self.loadShots(for: opened)
                self.gpu.projectFolder = opened.directory
                self.projectState = ProjectAppState.load(from: selected)
                self.rememberRecent(selected)
                self.applyJobChoices(opened.job)
                self.selectedImageID = opened.images.first?.id
                self.enterAdapter(at: selected, resume: fromLibrary)
                self.message = "Project opened. Your saved choices and final captions are preserved."
                self.migrateOutsideSkill()
                self.startImageAnalysis()
            }
        }
    }

    @discardableResult
    func releaseProject(keepProduction: Bool = false) async -> Bool {
        guard flushShots() else { return false }
        activePublishID = nil
        chatGPTWorkGeneration += 1
        await chatGPT.cancelAndWait()
        await openRouter.cancelAndWait()
        await huggingFace.cancelAndWait()
        stopImageAnalysis()
        editTask?.cancel()
        await editTask?.value
        if let prompt = pendingPrompt { answer(prompt, .cancel) }
        if demoMode, let directory = project?.directory,
           directory.standardizedFileURL == demoDirectory.standardizedFileURL {
            DemoProject.remove(at: directory)
        }
        projectAccess?.stopAccessingSecurityScopedResource()
        projectAccess = nil
        adapterID = nil
        adapterShots = nil
        if !keepProduction {
            productionAccess?.stopAccessingSecurityScopedResource()
            productionAccess = nil
            sceneShots = nil
            production = nil
        }
        workspace = .training
        project = nil
        projectState = ProjectAppState()
        analyses = [:]
        mappingProposals = [:]
        datasetAdvice = ""
        comparison = ""
        captionDrafts = [:]
        runPendingIDs = []
        usingPodCaptioner = false
        requestBaseURL = ""
        mappingUndo = []
        return true
    }

    func closeProject() async {
        if demoMode {
            activePublishID = nil
            task?.cancel()
            editTask?.cancel()
            await task?.value
            await editTask?.value
            let closingDemoWorkspace = gpu.demoMode
            if closingDemoWorkspace { await gpu.stopEverything() }
            guard await releaseProject() else { return }
            demoMode = false
            if closingDemoWorkspace {
                gpu = makeGPUWorkspace(demoMode: false)
                configureGPU()
            } else {
                // A crossed/stale demo flag must never stop or detach a real rented computer.
                gpu.projectFolder = nil
            }
            return
        }
        await stopTrainingWork()
        guard !gpu.hasRunningPod else { errorMessage = gpu.message; return }
        await releaseProject()
    }

    func stopTrainingWork(discardingPendingResult: Bool = false) async {
        await leaveComputerRunning()
        await gpu.stopEverything(discardingPendingResult: discardingPendingResult)
    }

    func saveProject() {
        do {
            if workspace.isProduction {
                guard flushShots() else { return }
            } else {
                try project?.save()
            }
            message = unsavedCaptionCount > 0
                ? "Project configuration saved. "
                + "Save your \(unsavedCaptionCount) caption drafts on Review before closing."
                : "Project saved."
        } catch { errorMessage = Self.describe(error) }
    }

    // MARK: Photos and analysis

    func importLocalFiles(_ files: [ImportFile], into directory: URL) async throws {
        for file in files {
            try Task.checkCancellation()
            guard let current = project, current.directory == directory else { throw CancellationError() }
            let image = try await current.copyImport(file)
            guard project?.directory == directory else {
                StudioProject.discardImport(at: image.url)
                throw CancellationError()
            }
            try project?.commitImport(image, origin: file.origin)
            completed += 1
        }
    }

    func importImages(_ urls: [URL]) {
        guard !urls.isEmpty, let directory = project?.directory else { return }
        perform("Importing training data…") {
            for url in urls {
                let accessed = url.startAccessingSecurityScopedResource()
                defer { if accessed { url.stopAccessingSecurityScopedResource() } }
                let files = try await StudioProject.filesForImport(at: [url], fromFolder: false)
                try await self.importLocalFiles(files, into: directory)
            }
            self.selectedImageID = self.project?.images.first?.id
            self.startImageAnalysis()
            self.message = "Training data imported. Review the selected images and clips before captioning."
        }
    }

    func importFolder(_ folder: URL) {
        guard let directory = project?.directory else { return }
        perform("Importing folder contents…") {
            let accessed = folder.startAccessingSecurityScopedResource()
            defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
            let files = try await StudioProject.filesForImport(
                at: MediaEditor.importableFiles(in: folder),
                fromFolder: true
            )
            try await self.importLocalFiles(files, into: directory)
            self.selectedImageID = self.project?.images.first?.id
            self.startImageAnalysis()
            self.message = "Imported \(files.count) images and clips, including subfolders."
        }
    }
}

@MainActor
extension StudioSession {
    func restoreCockpitRental() {
        guard !demoMode, cockpitPodRental == nil,
              CockpitPodRental.hasSavedRental(preferences) else { return }
        let rental = h3Rental()
        Task { await rental.refresh() }
    }

    func h3Rental() -> CockpitPodRental {
        if let cockpitPodRental { return cockpitPodRental }
        let rental = CockpitPodRental(preferences: preferences, credentials: { [weak self] in
            try self?.keyStore.read("runpod") ?? ""
        }, transport: gpu.transport)
        if rental.receipt?.protection == nil {
            rental.spendingLimit = gpu.budget.isFinite && gpu.budget > 0 ? gpu.budget : GPUWorkspace.defaultRentalBudget
            rental.idleMinutes = GPUWorkspace.normalizedIdleMinutes(gpu.idleMinutes)
        }
        cockpitPodRental = rental
        rental.startMonitoring()
        return rental
    }
}
