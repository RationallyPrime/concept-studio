import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia

struct SceneEdit: Codable, Equatable {
    enum FinishOverride: Hashable {
        case inherit, source, operation(SceneFinish.Settings)
    }

    struct Placement: Codable, Equatable {
        let placementID: UUID
        let shotID: ShotID
        var inFrame: Int?
        var outFrameExclusive: Int?
        var finishSettings: SceneFinish.Settings?
        var bypassSceneFinish: Bool?

        var finishOverride: FinishOverride {
            get {
                if let finishSettings { return .operation(finishSettings) }
                return bypassSceneFinish == true ? .source : .inherit
            }
            set {
                if case let .operation(settings) = newValue { finishSettings = settings } else { finishSettings = nil }
                bypassSceneFinish = newValue == .source ? true : nil
            }
        }

        func finish(using scene: SceneFinish.Settings?) -> SceneFinish.Settings? {
            switch finishOverride {
            case .inherit: scene
            case .source: nil
            case let .operation(settings): settings
            }
        }
    }

    var version = 1
    var placements: [Placement] = []
    var sceneFinish: SceneFinish.Settings?
    var loudness: LoudnessTarget?
    var chosenTakeByShot: [ShotID: String] = [:]
}

/// Project membership comes from the committed scene folders. Names and blocking come from PrevisCore.
struct ProductionProject: Identifiable {
    private struct Record: Codable {
        var version = 1
        let projectID: UUID
        var name: String
        var assets: [ProductionAsset] = []
        var defaultRenderModel: ShotRenderModel?
    }

    let directory: URL
    private var record: Record
    private(set) var scenes: [PrevisScene] = []

    var id: UUID {
        record.projectID
    }

    var name: String {
        record.name
    }

    var assets: [ProductionAsset] {
        record.assets
    }

    private var scenesDirectory: URL {
        directory.appendingPathComponent("scenes", isDirectory: true)
    }

    static func create(at directory: URL, name: String? = nil) throws -> Self {
        let files = FileManager.default
        let title = (name ?? directory.lastPathComponent).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw StudioError.message("Enter a project name.") }
        if files.fileExists(atPath: directory.path) {
            _ = try ProjectFolderKind.identify(at: directory)
            guard try files.contentsOfDirectory(atPath: directory.path).isEmpty else {
                throw StudioError.message("Choose a new or empty folder for this production.")
            }
        } else {
            try files.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let project = Self(directory: directory, record: Record(projectID: UUID(), name: title))
        // Publish once. Another creator must never overwrite a production's identity.
        let staging = directory.appendingPathComponent(".production-\(UUID().uuidString)")
        defer { try? files.removeItem(at: staging) }
        try JSONEncoder().encode(project.record).write(to: staging, options: .withoutOverwriting)
        try files.moveItem(at: staging, to: ProjectFolderKind.production.recordURL(in: directory))
        return project
    }

    static func open(at directory: URL) throws -> Self {
        guard try ProjectFolderKind.identify(at: directory) == .production else {
            throw StudioError.message("Choose a production project folder containing production.json.")
        }
        let data = try Data(contentsOf: ProjectFolderKind.production.recordURL(in: directory))
        let record = try JSONDecoder().decode(Record.self, from: data)
        guard record.version == 1 else {
            throw StudioError.message("This production uses an unsupported project version (\(record.version)).")
        }
        var project = Self(directory: directory, record: record)
        try project.reloadScenes()
        return project
    }

    var defaultRenderModel: ShotRenderModel {
        record.defaultRenderModel ?? .h3
    }

    mutating func saveDefaultRenderModel(_ model: ShotRenderModel) throws {
        var updated = record
        updated.defaultRenderModel = model == .h3 ? nil : model
        try AtomicFile.write(JSONEncoder().encode(updated), to: ProjectFolderKind.production.recordURL(in: directory))
        record = updated
    }

    mutating func saveAssets(_ assets: [ProductionAsset]) throws {
        var updated = record
        updated.assets = assets
        try AtomicFile.write(JSONEncoder().encode(updated), to: ProjectFolderKind.production.recordURL(in: directory))
        record = updated
    }

    func shotsURL(for sceneID: SceneID) -> URL {
        scenesDirectory.appendingPathComponent(sceneID).appendingPathComponent("shots.json")
    }

    func isSceneWritable(_ sceneID: SceneID) -> Bool {
        let url = shotsURL(for: sceneID)
        return [directory, url.deletingLastPathComponent(), url].allSatisfy {
            FileManager.default.isWritableFile(atPath: $0.path)
        }
    }

    func requireWritableScene(_ sceneID: SceneID) throws {
        guard isSceneWritable(sceneID) else { throw StudioError.message("This scene is read-only.") }
    }

    func editURL(for sceneID: SceneID) -> URL {
        scenesDirectory.appendingPathComponent(sceneID).appendingPathComponent("scene.json")
    }

    func checkPendingCockpitTake() throws {
        if try CockpitReceipt.read(in: directory)?.isPending == true {
            throw StudioError.message("Collect the outstanding Cockpit take on its original server first.")
        }
    }

    func edit(for sceneID: SceneID) throws -> SceneEdit {
        let url = editURL(for: sceneID)
        let edit = try JSONDecoder().decode(SceneEdit.self, from: Data(contentsOf: url))
        guard edit.version == 1 else { throw StudioError.message("This scene edit needs a newer app.") }
        return edit
    }

    mutating func createScene(named name: String) throws -> PrevisScene {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw StudioError.message("Enter a scene name.") }
        var scene = PrevisScene.make(
            id: UUID().uuidString, name: title, takeID: UUID().uuidString,
            shotID: UUID().uuidString, cameraMarkID: UUID().uuidString
        )
        scene.shots[0].canvas = .portrait9x16
        scene.shots[0].setRenderModel(defaultRenderModel)
        let files = FileManager.default
        let staging = scenesDirectory.appendingPathComponent(".\(scene.id)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: staging.appendingPathComponent("shots.json")
        )
        try AtomicFile.write(JSONEncoder().encode(SceneEdit()), to: staging.appendingPathComponent("scene.json"))
        try files.moveItem(at: staging, to: scenesDirectory.appendingPathComponent(scene.id, isDirectory: true))
        scenes.append(scene)
        sortScenes()
        return scene
    }

    mutating func reloadScenes() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: scenesDirectory.path) else {
            scenes = []
            return
        }
        let folders = try files.contentsOfDirectory(
            at: scenesDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )
        scenes = try folders.compactMap { folder in
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { return nil }
            let document = try JSONDecoder().decode(
                ShotsDocument.self, from: Data(contentsOf: folder.appendingPathComponent("shots.json"))
            )
            guard document.version <= ShotsDocument.currentVersion, document.scenes.count == 1,
                  let scene = document.scenes.first, scene.id == folder.lastPathComponent else {
                throw StudioError
                    .message("The planning file in scenes/\(folder.lastPathComponent) could not be opened.")
            }
            _ = try edit(for: scene.id)
            return scene
        }
        sortScenes()
    }

    private mutating func sortScenes() {
        scenes.sort {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }
}
