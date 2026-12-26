import Foundation
import PrevisCore
import ShotsMedia

extension StudioSession {
    func enterAdapter(at directory: URL, resume: Bool) {
        telemetry.record(.projectOpened(.adapter))
        do {
            let entry = try adapterLibrary.register(directory)
            step = resume && journeySteps.contains(entry.lastStep) ? entry.lastStep : .images
            adapterID = entry.id
            workspace = .adapter(entry.id)
        } catch {
            step = .images
            workspace = .training
            errorMessage = Self.describe(error)
        }
    }

    func openAdapter(_ id: UUID, comparingCheckpoints: Bool = false) {
        let selectComparison: @MainActor () -> Void = {
            if comparingCheckpoints {
                self.monitorTab = .results
                self.showTraining(.monitor)
            }
        }
        if adapterID == id, project != nil {
            showTraining()
            selectComparison()
            return
        }
        do {
            try openProject(url: adapterLibrary.resolve(id), fromLibrary: true, afterOpeningAdapter: selectComparison)
        } catch {
            if let entry = adapterLibrary.entries.first(where: { $0.id == id }) {
                adapterToRelink = (entry, comparingCheckpoints)
            } else { errorMessage = Self.describe(error) }
        }
    }

    func relinkAdapter(_ id: UUID, to directory: URL, comparingCheckpoints: Bool = false) {
        do {
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            try adapterLibrary.relink(id, to: directory)
            openAdapter(id, comparingCheckpoints: comparingCheckpoints)
        } catch { errorMessage = Self.describe(error) }
    }

    func enterProduction(_ opened: ProductionProject) {
        if demoMode || gpu.demoMode { gpu = compute.gpu }
        demoMode = false
        loadSavedChoices()
        if opened.directory.startAccessingSecurityScopedResource() { productionAccess = opened.directory }
        var opened = opened
        do {
            try worldLibrary.start(opened.world)
            // Another film may have published this version since.
            try opened.rememberWorldCommit(in: worldLibrary)
        } catch { errorMessage = Self.describe(error) }
        production = opened
        telemetry.record(.projectOpened(.production))
        workspace = .production(opened.id)
        rememberRecent(opened.directory)
        message = ""
    }

    func createProduction(at directory: URL) {
        changeProduction(at: directory, creating: true, sceneName: nil)
    }

    func startScene(
        named name: String, in directory: URL, creatingProduction: Bool, start: SceneStart = SceneStart()
    ) {
        changeProduction(at: directory, creating: creatingProduction, sceneName: name, start: start)
    }

    private func changeProduction(
        at directory: URL, creating: Bool, sceneName: String?, start: SceneStart = SceneStart()
    ) {
        let same = production?.directory.standardizedFileURL == directory.standardizedFileURL
        guard same || !refuseWhileComputerBusy(
            "Finish the current cloud GPU action or Stop everything before changing projects.", opensProject: true
        ) else { return }
        let startedFromSheet = showingNewScene && sceneName != nil
        whenConfirmed(same ? nil : discardDraftsConfirmation) {
            guard !startedFromSheet || self.showingNewScene else { return }
            self.perform(sceneName == nil ? "Creating your production…" : "Starting your scene…", reporting: .project) {
                let scoped = directory.startAccessingSecurityScopedResource()
                defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
                guard self.flushShots() else { return }
                var opened = try creating ? ProductionProject.create(at: directory) : ProductionProject
                    .open(at: directory)
                if creating, start.shape != nil || start.style != nil {
                    try opened.saveDefaults(shape: start.shape, style: start.style)
                }
                let scene = try sceneName.map { try opened.createScene(named: $0, start: start, asFilm: creating) }
                if same {
                    self.production = opened
                } else {
                    guard await self.releaseProject() else { return }
                    self.enterProduction(opened)
                }
                if let scene { self.openScene(scene.id) }
                self.showingNewScene = false
            }
        }
    }

    func selectProduction() {
        guard let production, flushShots() else { return }
        workspace = .production(production.id)
    }

    func selectCast() {
        guard let production, flushShots() else { return }
        workspace = .castWorld(production.id)
    }

    func selectAdapterLibrary() {
        guard flushShots() else { return }
        workspace = .adapterLibrary
    }

    func openScene(_ id: String, shotID: String? = nil, edit: Bool = false) {
        guard flushShots(), let production, let scene = production.scenes.first(where: { $0.id == id }) else { return }
        do {
            if sceneStores[id] == nil {
                let store = try production.sceneStore(for: scene)
                store.onError = { [weak self] in self?.errorMessage = $0 }
                sceneStores[id] = store
            }
            editingBlockout = false
            shotStep = .setup
            sceneShots = sceneStores[id]
            sceneShots?.defaultRenderModel = production.defaultRenderModel
            sceneShots?.defaultCanvas = production.defaultShape.startingCanvas
            if let shotID { sceneShots?.selectShot(shotID) }
            workspace = edit ? .sceneEdit(production.id, id) : .sceneShots(production.id, id)
            recents.rememberScene(id, in: production.directory)
            message = ""
        } catch { errorMessage = Self.describe(error) }
    }
}

@MainActor
extension ProductionProject {
    /// The one editor for a scene, shared by its shot pages and Blockout.
    func sceneStore(for scene: PrevisScene) throws -> ShotsStore {
        let store = try ShotsStore(
            catalog: .bundled(),
            document: ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            saveURL: shotsURL(for: scene.id), readOnly: !isSceneWritable(scene.id)
        )
        store.plateFolder = PlateImages.folder(inProject: directory)
        store.settlePlans = settlePlans
        return store
    }
}
