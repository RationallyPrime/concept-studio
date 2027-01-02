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
            show(error)
        }
    }

    func openAdapter(
        _ id: UUID, comparingCheckpoints: Bool = false, then: (@MainActor () -> Void)? = nil
    ) {
        let selectComparison: @MainActor () -> Void = {
            if comparingCheckpoints {
                self.monitorTab = .results
                self.showTraining(.monitor)
            }
            then?()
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
            } else { show(error) }
        }
    }

    func relinkAdapter(_ id: UUID, to directory: URL, comparingCheckpoints: Bool = false) {
        do {
            let scoped = directory.startAccessingSecurityScopedResource()
            defer { if scoped { directory.stopAccessingSecurityScopedResource() } }
            try adapterLibrary.relink(id, to: directory)
            openAdapter(id, comparingCheckpoints: comparingCheckpoints)
        } catch { show(error) }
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
        } catch { show(error) }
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
            let store = try editor(for: scene, in: production)
            editingBlockout = false
            shotStep = .setup
            sceneShots = store
            if let shotID { sceneShots?.selectShot(shotID) }
            workspace = edit ? .sceneEdit(production.id, id) : .sceneShots(production.id, id)
            recents.rememberScene(id, in: production.directory)
            message = ""
        } catch { show(error) }
    }

    /// The window keeps one editor for each scene it has opened, on screen or not.
    func editor(for scene: PrevisScene, in film: ProductionProject) throws -> ShotsStore {
        if let store = sceneStores[scene.id] { return store }
        let store = try film.sceneStore(for: scene)
        store.onError = { [weak self] in self?.show($0) }
        store.newShot = { [weak self] in
            guard let film = self?.production else { return .init() }
            return .init(model: film.defaultRenderModel, canvas: film.defaultShape.startingCanvas)
        }
        sceneStores[scene.id] = store
        return store
    }
}

@MainActor
extension ProductionProject {
    /// The one editor for a scene, shared by its shot pages and Blockout. It starts from what is saved now, which can
    /// be newer than `scene`.
    func sceneStore(for scene: PrevisScene) throws -> ShotsStore {
        let url = try FilmFile.blockout(scene.id).url(in: directory), readOnly = !isSceneWritable(scene.id)
        let document = try ShotsDocumentFile.load(from: url, recoverUnreadable: false).document
        let store = try ShotsStore(catalog: .bundled(), document: document, saveURL: url, readOnly: readOnly)
        store.plateFolder = PlateImages.folder(inProject: directory)
        if !readOnly { try settlePlans(in: document) }
        return store
    }
}
