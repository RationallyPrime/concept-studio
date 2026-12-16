import Foundation
import PrevisCore

public enum PassKind: String, Codable, Sendable, CaseIterable { case clean, pose, layout, matte }

public struct ExportOptions: Sendable, Equatable {
    public var passes: Set<PassKind>
    /// Produce both unlabelled render keys independently of video passes.
    public var renderKeys: Bool
    /// Where the scene's plate images are: a project's `Shots/Plates`. A shot blocked over a plate needs it.
    public var plateFolder: URL?
    /// Where built reference assets live: a project's `.conceptstudio/reference-assets`.
    public var referenceAssetFolder: URL?
    /// The scratch recordings beside the Shots document.
    public var audioDirectory: URL?

    public init(
        passes: Set<PassKind>,
        plateFolder: URL? = nil,
        referenceAssetFolder: URL? = nil,
        audioDirectory: URL? = nil,
        renderKeys: Bool = false
    ) {
        self.passes = passes
        self.renderKeys = renderKeys
        self.plateFolder = plateFolder
        self.referenceAssetFolder = referenceAssetFolder
        self.audioDirectory = audioDirectory
    }

    /// All four passes, with the plates and built reference assets of `project`.
    public static func standard(inProject project: URL, audioDirectory: URL? = nil) -> ExportOptions {
        ExportOptions(
            passes: Set(PassKind.allCases),
            plateFolder: PlateImages.folder(inProject: project),
            referenceAssetFolder: ReferenceAssetCatalog.folder(inProject: project),
            audioDirectory: audioDirectory
        )
    }

    /// All four passes.
    public static let standard = ExportOptions(passes: Set(PassKind.allCases))
}

public struct ExportProgress: Sendable, Equatable {
    public var step: String
    public var fractionCompleted: Double

    public init(step: String, fractionCompleted: Double) {
        self.step = step
        self.fractionCompleted = fractionCompleted
    }
}

public struct ExportedPackage: Sendable {
    public var url: URL
    public var manifest: PackageManifest
    package var hasLayoutBoxes = false

    public init(url: URL, manifest: PackageManifest) {
        self.url = url
        self.manifest = manifest
    }
}

/// Where a finished package goes: the extension seam later destinations plug into.
public protocol PackageDestination: Sendable {
    /// Where the exporter builds the package, on the destination's volume so delivery is a move.
    func stagingDirectory() throws -> URL
    func deliver(staged: URL, manifest: PackageManifest) async throws -> URL
}

/// Delivers to `<parent>/<shot-slug>/<YYYYMMDD-HHMMSS>-<N>f-<W>x<H>/`.
public struct FolderDestination: PackageDestination {
    public let parent: URL

    public init(parent: URL) {
        self.parent = parent
    }

    public func stagingDirectory() throws -> URL {
        let staging = parent.appendingPathComponent(".staging-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        return staging
    }

    public func deliver(staged: URL, manifest: PackageManifest) async throws -> URL {
        let shotFolder = parent.appendingPathComponent(PackageNames.slug(manifest.shot.name), isDirectory: true)
        try FileManager.default.createDirectory(at: shotFolder, withIntermediateDirectories: true)
        let name = "\(PackageNames.stamp(Date()))-\(manifest.frameCount)f-"
            + "\(manifest.canvas.width)x\(manifest.canvas.height)"
        var target = shotFolder.appendingPathComponent(name, isDirectory: true)
        var suffix = 2
        while FileManager.default.fileExists(atPath: target.path) {
            target = shotFolder.appendingPathComponent("\(name)-\(suffix)", isDirectory: true)
            suffix += 1
        }
        try FileManager.default.moveItem(at: staged, to: target)
        return target
    }
}

/// File and folder names inside packages.
enum PackageNames {
    /// Lowercase ASCII with dashes; "shot" when nothing usable is left.
    static func slug(_ name: String) -> String {
        let folded = name.folding(options: [.diacriticInsensitive, .caseInsensitive], locale: Locale(identifier: "en"))
        let words = folded.lowercased().split { !($0.isASCII && ($0.isLetter || $0.isNumber)) }
        return words.isEmpty ? "shot" : words.joined(separator: "-")
    }

    /// Entity slugs in entity order; a slug already taken gets -2, -3, …, whichever is first free, so no two
    /// entities ever share one (names like "Hero", "Hero" and "Hero-2" included).
    static func entitySlugs(_ names: [String]) -> [String] {
        var taken: Set<String> = []
        return names.map { name in
            let base = slug(name)
            var candidate = base, suffix = 2
            while taken.contains(candidate) {
                candidate = "\(base)-\(suffix)"
                suffix += 1
            }
            taken.insert(candidate)
            return candidate
        }
    }

    static func stamp(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }
}
