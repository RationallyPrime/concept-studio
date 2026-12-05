import ConceptCore
import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia

/// Read-only source inventory. Never use the dataset open or Shots repair paths to inspect an import.
struct LegacyProductionImport: Sendable {
    struct Selection: Sendable {
        var planning = true
        var references = true
        var cockpit = true
    }

    struct File: Codable, Sendable {
        let path: String
        let bytes: Int
    }

    let source: URL
    let destination: URL
    let productionID: UUID
    let files: [File]
    let scenes: [PrevisScene]
    let references: [ReferenceAssetRecord]
    let warnings: [String]

    static let planningPath = ".conceptstudio/shots.json"
    static let referencePath = ".conceptstudio/\(ReferenceAssetPaths.rootFolderName)"
    static let platesPath = "Shots/Plates"
    static let cockpitPath = ".conceptstudio/cockpit"
    static let rendersPath = "renders/cockpit"

    static func inspect(source: URL, destination: URL) throws -> Self {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let destAccess = destination.startAccessingSecurityScopedResource()
        defer { if destAccess { destination.stopAccessingSecurityScopedResource() } }
        guard try ProjectFolderKind.identify(at: source) == .adapter else {
            throw StudioError.message("Choose the original adapter folder containing job.yaml.")
        }
        let production = try ProductionProject.open(at: destination)
        var warnings: [String] = []
        var files: [File] = []
        func collect(_ path: String) throws {
            guard let url = ReferenceAssetCatalog.safeRelativeURL(path, base: source) else {
                warnings.append("External or symbolic link skipped: \(path).")
                return
            }
            guard FileManager.default.fileExists(atPath: url.path) else { return }
            let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isDirectoryKey, .fileSizeKey])
            if values.isDirectory == true {
                for child in try FileManager.default.contentsOfDirectory(atPath: url.path).sorted() {
                    try collect("\(path)/\(child)")
                }
            } else if values.isRegularFile == true {
                files.append(File(path: path, bytes: values.fileSize ?? 0))
            } else {
                warnings.append("Unsupported file skipped: \(path).")
            }
        }
        for path in [planningPath, referencePath, platesPath, cockpitPath, rendersPath] {
            try collect(path)
        }

        var scenes: [PrevisScene] = []
        if files.contains(where: { $0.path == planningPath }) {
            let data = try Data(contentsOf: source.appendingPathComponent(planningPath))
            if let document = try? JSONDecoder().decode(ShotsDocument.self, from: data),
               document.version <= ShotsDocument.currentVersion,
               Set(document.scenes.map(\.id)).count == document.scenes.count {
                scenes = document.scenes
            } else {
                warnings.append("The planning file could not be read. Its original bytes will be kept in the import.")
            }
        }
        let references = ReferenceAssetCatalog.builds(in: ReferenceAssetPaths.rootFolder(in: source))
        try inspectCollisionsAndReceipt(
            source: source,
            production: production,
            scenes: scenes,
            references: references,
            paths: Set(files.map(\.path)),
            warnings: &warnings
        )
        return Self(
            source: source,
            destination: destination,
            productionID: production.id,
            files: files,
            scenes: scenes,
            references: references,
            warnings: Array(Set(warnings)).sorted()
        )
    }

    private static func inspectCollisionsAndReceipt(
        source: URL,
        production: ProductionProject,
        scenes: [PrevisScene],
        references: [ReferenceAssetRecord],
        paths: Set<String>,
        warnings: inout [String]
    ) throws {
        let destination = production.directory
        let occupied = production.assets.map(\.slug) + ProjectReferenceLibrary.records(in: destination).map(\.slug)
        for slug in Set(references.map(\.slug)).sorted() where occupied.contains(where: {
            $0.caseInsensitiveCompare(slug) == .orderedSame
        }) {
            warnings.append("“\(slug)” already exists. The incoming asset will get a separate slug.")
        }
        for scene in scenes {
            for plate in scene.plates {
                if !plate.hasPlainFileName || !paths.contains("\(platesPath)/\(plate.file)") {
                    warnings.append("Missing plate in \(scene.name): \(plate.file).")
                } else if FileManager.default
                    .fileExists(atPath: destination.appendingPathComponent("\(platesPath)/\(plate.file)").path) {
                    warnings.append("The incoming plate \(plate.file) will get a separate filename.")
                }
            }
        }
        let audio = referencePath + "/" + ReferenceAssetPaths.audioFolderName + "/"
        let bundles = referencePath + "/" + ReferenceAssetPaths.bundlesFolderName + "/"
        for path in paths.sorted() where path.hasPrefix(audio) || path.hasPrefix(bundles) {
            guard let target = ReferenceAssetCatalog.safeRelativeURL(path, base: destination),
                  FileManager.default.fileExists(atPath: target.path) else { continue }
            let from = try Self.child(path, of: source)
            if try RunArtifacts.sha256(of: from) != RunArtifacts.sha256(of: target) {
                warnings.append(path.hasPrefix(audio)
                    ? "Existing voice clip kept; \(path) will be linked to its separate copy."
                    : "Bundle collision at \(path). The incoming bundle stays in the import folder.")
            }
        }
        let receipt = "\(cockpitPath)/latest.json"
        if paths.contains(receipt) {
            let data = try Data(contentsOf: source.appendingPathComponent(receipt))
            if let values = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               values["movieExtension"] == nil, values["outputExtensions"] == nil {
                warnings
                    .append(
                        "Unfinished Cockpit receipt. Collect on its original server, then copy the delivered files."
                    )
            }
        }
    }

    func selectedFiles(_ selection: Selection) -> [File] {
        files.filter {
            if $0.path == Self.planningPath || $0.path.hasPrefix(Self.platesPath + "/") { return selection.planning }
            if $0.path.hasPrefix(Self.referencePath + "/") { return selection.references || selection.planning }
            return selection.cockpit
        }
    }

    /// Persist all selected source bytes together, then publish validated planning folders last.
    /// The import map also journals interrupted publication. A retry never replaces a user's later edits.
    func copy(_ selection: Selection) throws -> URL {
        let access = source.startAccessingSecurityScopedResource()
        defer { if access { source.stopAccessingSecurityScopedResource() } }
        let destAccess = destination.startAccessingSecurityScopedResource()
        defer { if destAccess { destination.stopAccessingSecurityScopedResource() } }
        let current = try Self.inspect(source: source, destination: destination)
        guard current.productionID == productionID else {
            throw StudioError.message("The selected production changed. Choose the destination again.")
        }
        let chosen = current.selectedFiles(selection)
        guard !chosen.isEmpty else { throw StudioError.message("Select material to copy.") }
        let fm = FileManager.default
        let imports = try Self.child("imports", of: destination)
        let staging = imports.appendingPathComponent(".\(UUID().uuidString)", isDirectory: true)
        try fm.createDirectory(at: staging, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: staging) }
        let original = staging.appendingPathComponent("original", isDirectory: true)
        var hashes: [String: String] = [:]
        for file in chosen {
            try Task.checkCancellation()
            let target = try Self.child(file.path, of: original)
            try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
            try fm.copyItem(at: Self.child(file.path, of: source), to: target)
            hashes[file.path] = try RunArtifacts.sha256(of: target)
        }
        // Content plus source location identifies a repeat. A different adapter with coincidentally
        // equal planning bytes keeps a separate lineage in the import list.
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var identity = try encoder.encode(hashes)
        identity.append(contentsOf: source.resolvingSymlinksInPath().standardizedFileURL.path.utf8)
        let key = SHA256.hash(data: identity).map { String(format: "%02x", $0) }.joined()
        let target = try Self.child(key, of: imports)
        if !fm.fileExists(atPath: target.path) {
            let prepared = staging.appendingPathComponent("prepared", isDirectory: true)
            let destinationProject = try ProductionProject.open(at: destination)
            var plan = LegacyImportMap(sourcePath: source.path, files: hashes, problems: current.warnings)
            try plan.prepare(
                original: original,
                in: prepared,
                destination: destinationProject,
                importPlanning: selection.planning,
                key: String(key.prefix(8))
            )
            try plan.save(in: staging)
            try Task.checkCancellation()
            try fm.moveItem(at: staging, to: target)
        }
        var map = try LegacyImportMap.read(in: target)
        try map.publish(from: target, to: destination)
        // A path resolved before its first creation has no directory hint. Return the same
        // directory URL on first publication and on subsequent opens.
        return URL(fileURLWithPath: target.path, isDirectory: true)
    }

    static func child(_ path: String, of root: URL) throws -> URL {
        guard let url = ReferenceAssetCatalog.safeRelativeURL(path, base: root) else {
            throw StudioError.message("“\(path)” must be inside its project folder.")
        }
        return url
    }
}
