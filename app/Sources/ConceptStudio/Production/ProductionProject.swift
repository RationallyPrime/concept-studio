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
        var crop: SceneCrop?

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
    /// Older edits have only the chosen movie’s delivery time to go by.
    var chosenAtByShot: [ShotID: Date]?
}

/// What `production.json` holds.
private struct ProductionRecord: Codable {
    static let currentVersion = 2

    var version = Self.currentVersion
    let projectID: UUID
    var name: String
    var entries: [WorldEntry] = []
    var materials: [ProductionAsset] = []
    var defaultRenderModel: ShotRenderModel?
    /// Nil until someone chooses one.
    var defaultShape: ShotAspect?
    var defaultStyle: ShotStyle?
    /// Scenes in story order. A scene missing from it comes after the ones it lists, by name.
    var storyboard: [SceneID]?
    var world: WorldPin

    var assets: [ProductionAsset] {
        entries.flatMap(\.appearances) + materials
    }

    private enum CodingKeys: String, CodingKey {
        case version, projectID, name, entries, materials, defaultRenderModel, defaultShape, defaultStyle, storyboard,
             world
    }

    private enum FlatKeys: String, CodingKey {
        case assets
    }

    init(projectID: UUID, name: String) {
        self.projectID = projectID
        self.name = name
        world = .new(projectID, name: name)
    }

    /// Version 1 kept one flat list. Each of its assets becomes an entry with one appearance, or film material.
    /// The file itself changes only when the project is next saved.
    init(from decoder: Decoder) throws {
        let box = try decoder.container(keyedBy: CodingKeys.self)
        version = try box.decode(Int.self, forKey: .version)
        projectID = try box.decode(UUID.self, forKey: .projectID)
        name = try box.decode(String.self, forKey: .name)
        // A film made before Worlds gets its own, the same one each time it is opened.
        world = .new(projectID, name: name)
        guard (1 ... Self.currentVersion).contains(version) else { return }
        defaultRenderModel = try box.decodeIfPresent(ShotRenderModel.self, forKey: .defaultRenderModel)
        defaultShape = try box.decodeIfPresent(ShotAspect.self, forKey: .defaultShape)
        defaultStyle = try box.decodeIfPresent(ShotStyle.self, forKey: .defaultStyle)
        if version == 1 {
            let flat = try decoder.container(keyedBy: FlatKeys.self)
            for asset in try flat.decodeIfPresent([ProductionAsset].self, forKey: .assets) ?? [] {
                if let entry = WorldEntry(asset) { entries.append(entry) } else { materials.append(asset) }
            }
            version = Self.currentVersion
        } else {
            entries = try box.decode([WorldEntry].self, forKey: .entries)
            materials = try box.decode([ProductionAsset].self, forKey: .materials)
            storyboard = try box.decodeIfPresent([SceneID].self, forKey: .storyboard)
            world = try box.decodeIfPresent(WorldPin.self, forKey: .world) ?? world
        }
    }
}

/// Project membership comes from the committed scene folders. Names and blocking come from PrevisCore.
struct ProductionProject: Identifiable {
    let directory: URL
    private var record: ProductionRecord
    private(set) var scenes: [PrevisScene] = []
    /// Scene folders whose files cannot be read. Listed read-only; the folders are never written.
    private(set) var brokenScenes: [BrokenScene] = []

    struct BrokenScene: Identifiable, Equatable {
        let id: SceneID
        let reason: String
    }

    var id: UUID {
        record.projectID
    }

    var name: String {
        record.name
    }

    /// The Characters, Locations and Artifacts, each with its appearances.
    var entries: [WorldEntry] {
        record.entries
    }

    /// The film's own reference material: styles, movement clips, sounds and loose references.
    var materials: [ProductionAsset] {
        record.materials
    }

    func entry(of asset: ProductionAsset) -> WorldEntry? {
        entries.first { $0.appearances.contains { $0.id == asset.id } }
    }

    /// Everything a shot can bind to by slug: every appearance, then the film's material.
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
        let project = Self(directory: directory, record: ProductionRecord(projectID: UUID(), name: title))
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
        FilmHistory(film: directory).recover()
        let data = try Data(contentsOf: FilmFile.film.url(in: directory))
        let record = try JSONDecoder().decode(ProductionRecord.self, from: data)
        guard record.version == ProductionRecord.currentVersion else {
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
        try save(updated, as: FilmChange(name: "Change model for new shots", place: place))
    }

    /// The shape new shots in this film start with.
    var defaultShape: ShotAspect {
        record.defaultShape ?? .portrait
    }

    /// The style chosen for this film, or the one its World brought.
    var chosenStyle: ShotStyle? {
        record.defaultStyle
    }

    /// New shots start with these. Shots that already have settings of their own keep them.
    mutating func saveDefaults(shape: ShotAspect? = nil, style: ShotStyle? = nil) throws {
        try requireWritable()
        var updated = record
        updated.defaultShape = shape ?? record.defaultShape
        updated.defaultStyle = style ?? record.defaultStyle
        try save(updated, as: FilmChange(
            name: shape == nil ? "Change film style" : "Change film shape", place: place
        ))
    }

    /// The one World this film belongs to, and the exact version of it the film uses.
    var world: WorldPin {
        record.world
    }

    /// A change a person can take back. Pass false for what nobody may: a recording made or removed.
    mutating func saveWorld(
        entries: [WorldEntry], materials: [ProductionAsset], undoable: Bool = true
    ) throws {
        try requireWritable()
        var updated = record
        updated.entries = entries
        updated.materials = materials
        let change = FilmChange(world: assets, to: entries.flatMap(\.appearances) + materials)
        try save(updated, as: undoable ? change : nil)
    }

    /// `basis` is the description the new one was written over, which can be older than this project: a person types
    /// for
    /// a while before saving. Refused when a different one is saved by now.
    mutating func saveDescription(_ text: String, replacing basis: String, of id: UUID) throws {
        try requireWritable()
        guard let asset = assets.first(where: { $0.id == id }) else { return }
        func describing(_ words: String) -> ProductionRecord {
            func describe(_ asset: ProductionAsset) -> ProductionAsset {
                var asset = asset
                if asset.id == id { asset.description = words }
                return asset
            }
            var copy = record
            copy.entries = record.entries.map { $0.mapAppearances(describe) }
            copy.materials = record.materials.map(describe)
            return copy
        }
        let change = FilmChange(name: "Edit description", place: asset.place)
        try save(describing(text), replacing: describing(basis), as: change)
    }

    /// Moving between versions of a World also files RefPacks and adapters, which Undo leaves alone. Its versions are
    /// the way back, so this isn't a step. `style` becomes the film's own, also when it is nil.
    mutating func saveWorld(
        entries: [WorldEntry], materials: [ProductionAsset], pin: WorldPin, style: ShotStyle?
    ) throws {
        try requireWritable()
        var updated = record
        updated.defaultStyle = style
        updated.entries = entries
        updated.materials = materials
        updated.world = pin
        try save(updated, as: nil)
    }

    mutating func saveWorld(entries: [WorldEntry], materials: [ProductionAsset], pin: WorldPin) throws {
        try saveWorld(entries: entries, materials: materials, pin: pin, style: record.defaultStyle)
    }

    /// Without a change to name it isn't a step of Undo. What another copy of Studio saved since this film was read
    /// stays, and
    /// is here afterwards.
    private mutating func save(
        _ updated: ProductionRecord, replacing original: ProductionRecord? = nil, as change: FilmChange?
    ) throws {
        let base = original ?? record, place = change?.place ?? place
        record = try history.save(change) { film in
            let merged = try film.merge(
                updated, replacing: base, over: film.read(ProductionRecord.self, from: .film), in: .film, at: place
            )
            let slugs = merged.assets.map { $0.slug.lowercased() }
            guard Set(slugs).count == slugs.count else {
                throw StudioError.message("Another asset already uses this reference slug.")
            }
            return merged
        }
    }

    private var place: FilmPlace {
        FilmPlace(title: name)
    }

    static func checkRecord(_ data: Data) throws {
        let record = try JSONDecoder().decode(ProductionRecord.self, from: data)
        guard record.version == ProductionRecord.currentVersion else {
            throw StudioError.message("This production uses an unsupported project version (\(record.version)).")
        }
    }

    /// What Cast & World holds once `film` is saved.
    static func assets(in film: FilmTransaction) throws -> [ProductionAsset] {
        try film.read(ProductionRecord.self, from: .film)?.assets ?? []
    }

    var isWritable: Bool {
        let recordURL = ProjectFolderKind.production.recordURL(in: directory)
        return FileManager.default.isWritableFile(atPath: directory.path)
            && FileManager.default.isWritableFile(atPath: recordURL.path)
    }

    func requireWritable() throws {
        guard isWritable else { throw StudioError.message("This production is read-only.") }
    }

    func shotsURL(for sceneID: SceneID) -> URL {
        scenesDirectory.appendingPathComponent(sceneID).appendingPathComponent("shots.json")
    }

    func isSceneWritable(_ sceneID: SceneID) -> Bool {
        guard !brokenScenes.contains(where: { $0.id == sceneID }) else { return false }
        let url = shotsURL(for: sceneID)
        return [directory, url.deletingLastPathComponent(), url].allSatisfy {
            FileManager.default.isWritableFile(atPath: $0.path)
        }
    }

    func requireWritableScene(_ sceneID: SceneID) throws {
        try requireNotBroken(sceneID)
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

    /// Refused for a broken scene, so every edit that starts by reading the edit also stops there.
    func edit(for sceneID: SceneID) throws -> SceneEdit {
        try requireNotBroken(sceneID)
        guard let edit = try history.read(SceneEdit.self, from: .cut(sceneID)) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return try Self.supported(edit)
    }

    func requireNotBroken(_ sceneID: SceneID) throws {
        if let broken = brokenScenes.first(where: { $0.id == sceneID }) {
            throw StudioError.message("This scene is read-only: \(broken.reason)")
        }
    }

    private static func readEdit(at url: URL) throws -> SceneEdit {
        try supported(JSONDecoder().decode(SceneEdit.self, from: Data(contentsOf: url)))
    }

    private static func supported(_ edit: SceneEdit) throws -> SceneEdit {
        guard edit.version == 1 else { throw StudioError.message("This scene edit needs a newer app.") }
        return edit
    }

    /// The one readability and version check for a scene folder's files, used when listing scenes.
    private static func readScene(_ id: SceneID, in film: URL) throws -> PrevisScene {
        let blockout = try FilmFile.blockout(id).url(in: film), cut = try FilmFile.cut(id).url(in: film)
        let loaded: ShotsDocumentFile.Loaded
        do { loaded = try ShotsDocumentFile.load(from: blockout, recoverUnreadable: false) } catch {
            throw StudioError.message("The planning file could not be read.")
        }
        guard !loaded.readOnly else { throw StudioError.message("The planning file needs a newer ConceptStudio.") }
        guard loaded.document.scenes.count == 1, let scene = loaded.document.scenes.first, scene.id == id else {
            throw StudioError.message("The planning file does not match its scene folder.")
        }
        do { _ = try readEdit(at: cut) } catch let error as StudioError {
            throw error
        } catch { throw StudioError.message("The scene edit could not be read.") }
        return scene
    }

    /// `cast` is who and what the scene starts with, and its first shot gets them too. `style` is only for a scene that
    /// looks different from the rest of the film.
    mutating func createScene(
        named name: String, cast: [SceneCastMember] = [], style: ShotStyle? = nil
    ) throws -> PrevisScene {
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw StudioError.message("Enter a scene name.") }
        var scene = PrevisScene.make(
            id: UUID().uuidString, name: title, takeID: UUID().uuidString,
            shotID: UUID().uuidString, cameraMarkID: UUID().uuidString
        )
        scene.shots[0].canvas = defaultShape.startingCanvas
        scene.shots[0].setRenderModel(defaultRenderModel)
        scene.shots[0].referenceAssetSlugs = cast.map(\.slug)
        _ = try FilmFile.blockout(scene.id).url(in: directory)
        let files = FileManager.default
        let staging = scenesDirectory.appendingPathComponent(".\(scene.id)", isDirectory: true)
        try files.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? files.removeItem(at: staging) }
        try ShotsDocumentFile.save(
            ShotsDocument(version: ShotsDocument.currentVersion, scenes: [scene]),
            to: staging.appendingPathComponent("shots.json")
        )
        try AtomicFile.write(JSONEncoder().encode(SceneEdit()), to: staging.appendingPathComponent("scene.json"))
        if !cast.isEmpty {
            try AtomicFile.write(JSONEncoder().encode(cast), to: staging.appendingPathComponent(Self.sceneCastFile))
        }
        if let style {
            try AtomicFile.write(JSONEncoder().encode(style), to: staging.appendingPathComponent(Self.sceneStyleFile))
        }
        // The order goes first: a listed scene with no folder is ignored, so a failed move leaves nothing behind.
        try saveStoryboard(storyboard + [scene.id], as: nil)
        try files.moveItem(at: staging, to: scenesDirectory.appendingPathComponent(scene.id, isDirectory: true))
        scenes.append(scene)
        sortScenes()
        return scene
    }

    mutating func reloadScenes() throws {
        let files = FileManager.default
        guard files.fileExists(atPath: scenesDirectory.path) else {
            scenes = []
            brokenScenes = []
            return
        }
        let folders = try files.contentsOfDirectory(
            at: scenesDirectory, includingPropertiesForKeys: [.isDirectoryKey], options: .skipsHiddenFiles
        )
        var good: [PrevisScene] = []
        var broken: [BrokenScene] = []
        for folder in folders {
            guard try folder.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else { continue }
            do { try good.append(Self.readScene(folder.lastPathComponent, in: directory)) } catch {
                broken.append(BrokenScene(id: folder.lastPathComponent, reason: error.localizedDescription))
            }
        }
        scenes = good
        brokenScenes = broken.sorted { $0.id < $1.id }
        sortScenes()
    }

    /// Every scene folder in story order, unreadable ones included, so a repaired scene returns to its place.
    var storyboard: [SceneID] {
        let present = Set(scenes.map(\.id) + brokenScenes.map(\.id))
        let listed = (record.storyboard ?? []).filter(present.contains)
        return listed + (scenes.map(\.id) + brokenScenes.map(\.id)).filter { !listed.contains($0) }
    }

    /// Moves a scene so that it comes right before another, or last. Nothing inside either scene changes.
    mutating func moveScene(_ id: SceneID, before next: SceneID?) throws {
        guard id != next, scenes.contains(where: { $0.id == id }) else { return }
        var order = storyboard.filter { $0 != id }
        order.insert(id, at: next.flatMap(order.firstIndex) ?? order.endIndex)
        guard order != storyboard else { return }
        try saveStoryboard(order, as: "Move scene")
        sortScenes()
    }

    private mutating func saveStoryboard(_ order: [SceneID], as name: String?) throws {
        try requireWritable()
        var updated = record
        updated.storyboard = order
        try save(updated, as: name.map { FilmChange(name: $0, place: place) })
    }

    private mutating func sortScenes() {
        let listed = record.storyboard ?? []
        scenes.sort {
            switch (listed.firstIndex(of: $0.id), listed.firstIndex(of: $1.id)) {
            case let (first?, second?): return first < second
            case (_?, nil): return true
            case (nil, _?): return false
            case (nil, nil):
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
            }
        }
    }
}
