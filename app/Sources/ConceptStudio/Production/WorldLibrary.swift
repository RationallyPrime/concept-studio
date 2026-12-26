import ConceptCore
import CryptoKit
import Foundation
import ShotsMedia

/// One exact, unchangeable version of a World as files: `world.json`, one JSON file per entry, and their media.
///
/// Media sits at the same relative paths as in a film, so moving an entry between the two is a file copy.
struct WorldVersion: Sendable {
    struct Manifest: Codable, Sendable {
        static let currentFormat = 1

        var format = Self.currentFormat
        let worldID: UUID
        var name: String
        /// The style its films start with, when the World has one.
        var style: ShotStyle?
    }

    let folder: URL
    let manifest: Manifest
    let entries: [WorldEntry]

    static func manifestURL(in folder: URL) -> URL {
        folder.appendingPathComponent("world.json")
    }

    static func entryURL(_ id: UUID, in folder: URL) -> URL {
        folder.appendingPathComponent("entries/\(id.uuidString).json")
    }

    static func load(from folder: URL) throws -> Self {
        let manifest: Manifest
        do {
            manifest = try JSONDecoder().decode(Manifest.self, from: Data(contentsOf: manifestURL(in: folder)))
        } catch { throw StudioError.message("This folder is not a World.") }
        guard manifest.format == Manifest.currentFormat else {
            throw StudioError.message("“\(manifest.name)” needs a newer ConceptStudio.")
        }
        let list = folder.appendingPathComponent("entries")
        let files = FileManager.default.fileExists(atPath: list.path)
            ? try FileManager.default.contentsOfDirectory(at: list, includingPropertiesForKeys: nil) : []
        let entries = try files.filter { $0.pathExtension == "json" }.map { file in
            let entry: WorldEntry
            do {
                entry = try JSONDecoder().decode(WorldEntry.self, from: Data(contentsOf: file))
            } catch { throw StudioError.message("“\(file.lastPathComponent)” in “\(manifest.name)” can’t be read.") }
            guard file.deletingPathExtension().lastPathComponent == entry.id.uuidString else {
                throw StudioError.message("“\(file.lastPathComponent)” in “\(manifest.name)” has another entry’s name.")
            }
            return entry
        }
        let slugs = entries.flatMap(\.appearances).map { $0.slug.lowercased() }
        guard Set(slugs).count == slugs.count, slugs.allSatisfy(ReferenceAssetSlug.isValid) else {
            throw StudioError.message("Two appearances in “\(manifest.name)” share a reference name.")
        }
        // A downloaded World may only name files in its own appearances' folders.
        for appearance in entries.flatMap(\.appearances) {
            let home = "Cast & World/\(appearance.id.uuidString)/"
            let paths = appearance.pictures.flatMap { [$0.original, $0.approvedCut].compactMap(\.self) }
            guard paths.allSatisfy({ $0.hasPrefix(home) && !$0.split(separator: "/").contains("..") }) else {
                throw StudioError.message("“\(appearance.title)” in “\(manifest.name)” names a picture elsewhere.")
            }
        }
        return Self(
            folder: folder, manifest: manifest,
            entries: entries.sorted { ($0.name, $0.id.uuidString) < ($1.name, $1.id.uuidString) }
        )
    }

    /// A version keeps its name for good, so one that arrives without a file must not take that name.
    func requireMedia() throws {
        let pictures = entries.flatMap(\.appearances).flatMap(\.pictures)
            .flatMap { [$0.original, $0.approvedCut].compactMap(\.self) }
            .map { folder.appendingPathComponent($0) }
        let root = ReferenceAssetCatalog.folder(inProject: folder)
        let builds = ReferenceAssetCatalog.builds(in: root)
        let packs = builds.flatMap { build in
            build.receipt.artifacts.map { build.buildDirectory.appendingPathComponent($0.path) }
        }
        // The catalog leaves out a build that has lost everything but its receipt.
        let whole = Set(builds.map { $0.buildDirectory.resolvingSymlinksInPath().path })
        let empty = FileManager.default.enumerator(at: root, includingPropertiesForKeys: nil)?.lazy
            .compactMap { $0 as? URL }.filter { $0.lastPathComponent == "receipt.json" }
            .map { $0.deletingLastPathComponent().resolvingSymlinksInPath() }
            .first { !whole.contains($0.path) }.map { "RefPack \($0.lastPathComponent)" }
        let files = (pictures + packs).first { !FileManager.default.fileExists(atPath: $0.path) }?.lastPathComponent
        let adapter = entries.flatMap(\.appearances).flatMap(\.hubAdapters)
            .first { ReferenceAssetPaths.confinedURL(relativePath: $0.relativePath, in: folder) == nil }?.relativePath
        guard let lost = files ?? empty ?? adapter else { return }
        throw StudioError.message(
            "“\(manifest.name)” isn’t complete on Hugging Face: \(lost) is missing. Ask whoever "
                + "published it to publish again."
        )
    }

    static func data(_ value: some Encodable) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        return try encoder.encode(value) + Data("\n".utf8)
    }

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

/// Every World version this Mac holds, saved here or downloaded. A version never changes once it is in.
///
/// `<world>/versions/<version>` is a `WorldVersion` folder named by its content, so a version is the same one whether
/// it was made here or downloaded.
struct WorldLibrary: Sendable {
    struct Version: Codable, Equatable, Identifiable, Sendable {
        let id: String
        let date: Date
        let note: String
    }

    struct World: Identifiable, Equatable, Sendable {
        let id: UUID
        let name: String
        /// Oldest first.
        let versions: [Version]
        var hub: WorldHubLink?
    }

    private struct Index: Codable {
        var name: String
        var versions: [Version] = []
        var hub: WorldHubLink?
    }

    let root: URL

    func worlds() -> [World] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap(UUID.init(uuidString:)).compactMap(world)
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    func world(_ id: UUID) -> World? {
        (try? index(id)).map { World(id: id, name: $0.name, versions: $0.versions, hub: $0.hub) }
    }

    func open(_ version: String, of world: UUID) throws -> WorldVersion {
        let folder = folder(version, of: world)
        guard FileManager.default.fileExists(atPath: folder.path) else {
            throw StudioError.message("This version of the World isn’t on this Mac.")
        }
        let opened = try WorldVersion.load(from: folder)
        guard opened.manifest.worldID == world else { throw StudioError.message("This folder is another World.") }
        return opened
    }

    /// Files a complete version folder under its name. The folder is moved in, so give it a temporary one.
    func add(
        _ staged: URL, as version: String, note: String, date: Date = Date(), asOldest: Bool = false
    ) throws {
        let opened = try WorldVersion.load(from: staged)
        guard !version.isEmpty, version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber) }) else {
            throw StudioError.message("This World version has an invalid name.")
        }
        let world = opened.manifest.worldID
        let target = folder(version, of: world)
        let files = FileManager.default
        try files.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
        if files.fileExists(atPath: target.path) {
            try files.removeItem(at: staged)
        } else {
            try files.moveItem(at: staged, to: target)
        }
        var index = (try? index(world)) ?? Index(name: opened.manifest.name)
        let filed = Version(id: version, date: date, note: note)
        if asOldest {
            if !index.versions.contains(where: { $0.id == version }) { index.versions.insert(filed, at: 0) }
        } else {
            index.name = opened.manifest.name
            index.versions.removeAll { $0.id == version }
            index.versions.append(filed)
        }
        try AtomicFile.write(WorldVersion.data(index), to: indexURL(world))
    }

    /// Makes a version already here the newest one.
    func promote(_ version: String, of world: UUID) throws {
        let name = try open(version, of: world).manifest.name
        var index = try index(world)
        guard let at = index.versions.firstIndex(where: { $0.id == version }) else { return }
        index.versions.append(index.versions.remove(at: at))
        index.name = name
        try AtomicFile.write(WorldVersion.data(index), to: indexURL(world))
    }

    func save(_ hub: WorldHubLink, for world: UUID) throws {
        var index = try index(world)
        index.hub = hub
        try AtomicFile.write(WorldVersion.data(index), to: indexURL(world))
    }

    /// A folder on the library's own disk, so filing it is a move.
    func staging() throws -> URL {
        let folder = root.appendingPathComponent(".new-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        return folder
    }

    private func index(_ world: UUID) throws -> Index {
        try JSONDecoder().decode(Index.self, from: Data(contentsOf: indexURL(world)))
    }

    private func indexURL(_ world: UUID) -> URL {
        root.appendingPathComponent(world.uuidString).appendingPathComponent("index.json")
    }

    private func folder(_ version: String, of world: UUID) -> URL {
        root.appendingPathComponent(world.uuidString).appendingPathComponent("versions").appendingPathComponent(version)
    }
}
