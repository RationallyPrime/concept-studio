import AVFoundation
import Foundation
import ImageIO
import PrevisCore

/// Checks a package against its own manifest, for the passes it lists (CONTRACTS section 8.3). An empty result
/// means valid.
public enum PackageValidator {
    public static func problems(at packageURL: URL) async -> [String] {
        let canonicalPackage = packageURL.resolvingSymlinksInPath().standardizedFileURL
        guard let manifestURL = confinedURL("manifest.json", in: canonicalPackage),
              let data = try? Data(contentsOf: manifestURL),
              let manifest = try? JSONDecoder().decode(PackageManifest.self, from: data)
        else { return ["manifest.json is missing or doesn't decode."] }
        guard manifest.format == PackageManifest.formatName,
              PackageManifest.supportedFormatVersions.contains(manifest.formatVersion)
        else {
            return [
                "manifest.json is \(manifest.format) version \(manifest.formatVersion), "
                    + "which this validator doesn't know.",
            ]
        }
        var problems: [String] = []
        let model = manifest.renderModel ?? .h3
        if !model.isValid(manifest.frameCount) {
            problems.append("The frame count \(manifest.frameCount) is off the \(model.title) grid.")
        }
        let repeated = Dictionary(grouping: manifest.files.map(\.path)) { $0 }.filter { $0.value.count > 1 }.keys
        problems += repeated.sorted().map { "\($0) is listed more than once." }
        let size = manifest.canvas.pixelSize
        for file in manifest.files {
            guard let url = confinedURL(file.path, in: canonicalPackage) else {
                problems.append("\(file.path) escapes the package folder.")
                continue
            }
            guard FileManager.default.fileExists(atPath: url.path) else {
                problems.append("\(file.path) is listed but missing.")
                continue
            }
            if file.role == .scratchAudio {
                problems += await audioProblems(url, path: file.path)
                continue
            }
            switch url.pathExtension.lowercased() {
            case "png":
                let keySized = file.variant?.isKeySized ?? false
                // A package of the first plate build states each still's own size.
                let expected = file.pixelSize ?? (keySized ? manifest.keyCanvas?.pixelSize ?? size : size)
                problems += stillProblems(
                    url, path: file.path, size: expected,
                    kind: file.pixelSize != nil ? "manifest" : keySized ? "key" : "canvas"
                )
            case "mp4":
                if file.frameCount != manifest.frameCount {
                    problems.append("\(file.path) is listed without the package's frame count \(manifest.frameCount).")
                }
                problems += await videoProblems(url, path: file.path, frameCount: manifest.frameCount, size: size)
            case "safetensors":
                problems += safetensorsProblems(url, path: file.path)
            default:
                if file.role == .refpack || file.role == .refmod {
                    problems += safetensorsProblems(url, path: file.path)
                } else if file.role == .refmap {
                    problems += refmapProblems(url, path: file.path)
                }
            }
        }
        problems += guideProblems(manifest)
        problems += plateProblems(manifest)
        problems += referenceAssetProblems(manifest)
        if manifest.passes.contains(.matte) {
            problems += matteProblems(manifest, packageURL: packageURL)
        }
        return problems
    }

    private static func audioProblems(_ url: URL, path: String) async -> [String] {
        let tracks = try? await AVURLAsset(url: url).loadTracks(withMediaType: .audio)
        return tracks?.isEmpty == false ? [] : ["\(path) has no readable audio track."]
    }

    private static func safetensorsProblems(_ url: URL, path: String) -> [String] {
        do {
            _ = try SafetensorsHeader.read(at: url)
            return []
        } catch {
            return ["\(path) \(error.localizedDescription)"]
        }
    }

    private static func refmapProblems(_ url: URL, path: String) -> [String] {
        guard let data = try? Data(contentsOf: url),
              (try? JSONDecoder().decode(ShotReferenceMap.self, from: data)) != nil
        else { return ["\(path) isn't a readable reference map."] }
        return []
    }

    private static func referenceAssetProblems(_ manifest: PackageManifest) -> [String] {
        guard !manifest.referenceAssets.isEmpty else { return [] }
        let filePaths = Set(manifest.files.map(\.path))
        var problems: [String] = []
        if !manifest.files.contains(where: { $0.role == .refmap }) {
            problems.append("The package carries reference assets but has no reference map file.")
        }
        for asset in manifest.referenceAssets {
            for path in [asset.refpackFile, asset.refpackAudioFile, asset.refmodFile].compactMap(\.self)
                where !filePaths.contains(path) {
                problems.append("Reference asset \"\(asset.slug)\" names \(path), which isn't listed in files.")
            }
        }
        return problems
    }

    private static func stillProblems(_ url: URL, path: String, size: PixelSize, kind: String) -> [String] {
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int
        else { return ["\(path) isn't a readable image."] }
        guard width == size.width, height == size.height else {
            return ["\(path) is \(width) × \(height), not the \(kind)'s \(size.width) × \(size.height)."]
        }
        return []
    }

    private static func videoProblems(_ url: URL, path: String, frameCount: Int, size: PixelSize) async -> [String] {
        do {
            return try await VideoInspector.problems(
                in: VideoInspector.facts(url),
                name: path,
                frameCount: frameCount,
                size: size
            )
        } catch {
            return ["\(path) can't be read: \(error.localizedDescription)"]
        }
    }

    /// Each still-producing pass needs its first and last guide.
    private static func guideProblems(_ manifest: PackageManifest) -> [String] {
        let variants: [PassKind: PackageFile.Variant] = [.clean: .clean, .pose: .pose, .layout: .layout]
        return manifest.passes.compactMap { pass in variants[pass].map { (pass, $0) } }.flatMap { pass, variant in
            [PackageFile.Position.first, .last].compactMap { position in
                manifest.files.contains { $0.role == .guide && $0.variant == variant && $0.position == position }
                    ? nil : "The \(pass.rawValue) pass has no \(position.rawValue) guide still."
            }
        }
    }

    /// A shot blocked over a plate carries the composition guide for its first frame, at a stated key size of the
    /// canvas's shape, and its staging in words.
    private static func plateProblems(_ manifest: PackageManifest) -> [String] {
        guard let plate = manifest.plate else { return [] }
        var problems: [String] = []
        if !manifest.files.contains(where: { $0.variant == .composition && $0.position == .first }) {
            problems.append("The shot is blocked over the plate \"\(plate.name)\" but has no composition guide.")
        }
        if !manifest.files.contains(where: { $0.role == .staging }) {
            problems.append("The shot is blocked over the plate \"\(plate.name)\" but has no staging description.")
        }
        if manifest.keyCanvas == nil {
            problems.append("The shot is blocked over a plate but the manifest gives no key size.")
        }
        return problems
    }

    /// With the matte pass, every actor in `shot.json` needs a matte video.
    private static func matteProblems(_ manifest: PackageManifest, packageURL: URL) -> [String] {
        let canonicalPackage = packageURL.resolvingSymlinksInPath().standardizedFileURL
        guard let shotURL = confinedURL("shot.json", in: canonicalPackage),
              let data = try? Data(contentsOf: shotURL),
              let description = try? JSONDecoder().decode(DescribedSubjects.self, from: data)
        else { return ["shot.json is missing or doesn't decode, so the actors' mattes can't be checked."] }
        return description.subjects.filter(\.isActor).compactMap { actor in
            manifest.files.contains { $0.role == .matte && $0.entityID == actor.entityID && $0.frameCount != nil }
                ? nil : "\(actor.name) has no matte video."
        }
    }

    private static func confinedURL(_ relativePath: String, in canonicalPackage: URL) -> URL? {
        ReferenceAssetCatalog.safeRelativeURL(relativePath, base: canonicalPackage)
    }
}

/// The part of `shot.json` the validator reads.
private struct DescribedSubjects: Decodable {
    var subjects: [DescribedSubject]
}

private struct DescribedSubject: Decodable {
    var entityID: EntityID, name: String, isActor: Bool
}
