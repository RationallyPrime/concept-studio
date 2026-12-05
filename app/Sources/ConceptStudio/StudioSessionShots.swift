import Foundation
import PrevisCore
import ShotsMedia

extension StudioSession {
    var canShowShots: Bool {
        (workspace.isProduction || adapterShots == nil) ? selectedSceneID != nil : adapterShots != nil
    }

    func showShots() {
        if workspace.isProduction || adapterShots == nil, let selectedSceneID { openScene(selectedSceneID); return }
        guard project != nil, adapterShots != nil, flushShots() else { return }
        workspace = .shots
    }

    func showTraining(_ destination: StudioStep? = nil) {
        guard project != nil, flushShots() else { return }
        if let destination { step = destination }
        workspace = adapterID.map(StudioWorkspace.adapter) ?? .training
    }

    func loadShots(for project: StudioProject) {
        do {
            let catalog = try ContentCatalog.bundled()
            let url = ShotsDocumentFile.url(in: project.directory)
            let existed = FileManager.default.fileExists(atPath: url.path)
            let loaded = try ShotsDocumentFile.load(from: url)
            let document = demoMode && !existed ? ShotsSamples.twoPersonWalk() : loaded.document
            let store = ShotsStore(catalog: catalog, document: document, saveURL: url, readOnly: loaded.readOnly)
            store.onError = { [weak self] in self?.errorMessage = $0 }
            store.plateFolder = PlateImages.folder(inProject: project.directory)
            adapterShots = store
            if let notice = loaded.notice { errorMessage = notice }
        } catch {
            adapterShots = nil
            errorMessage = Self.describe(error)
        }
    }

    func flushShots() -> Bool {
        do {
            try adapterShots?.flush()
            try sceneShots?.flush()
            if let scene = sceneShots?.document.scenes.first,
               let index = production?.scenes.firstIndex(where: { $0.id == scene.id }),
               production?.scenes[index] != scene {
                try production?.reloadScenes()
            }
            return true
        } catch {
            errorMessage = Self.describe(error)
            return false
        }
    }
}
