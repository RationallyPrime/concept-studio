import AppKit
import ConceptCore
import Foundation
import ImageIO
import Observation
import SwiftUI
import UniformTypeIdentifiers

struct PhotoImportSummary: Equatable, Sendable {
    var added = 0
    var already = 0
    var skipped = 0

    var message: String {
        let imported = added == 1 ? "1 image or clip imported." : "\(added) images or clips imported."
        var parts = [imported]
        if already > 0 {
            parts.append(already == 1 ? "1 was already in this project." : "\(already) were already in this project.")
        }
        if skipped > 0 {
            parts.append(skipped == 1 ? "1 could not be imported." : "\(skipped) could not be imported.")
        }
        return parts.joined(separator: " ")
    }
}

enum PhotoImportOrigin {
    static func label(albumTitle: String?) -> String {
        guard let trimmed = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "Apple Photos"
        }
        return "Apple Photos · \(trimmed)"
    }
}

/// PhotosPicker deletes its received video URL once the FileRepresentation closure returns,
/// so the video is copied into a temporary directory owned by this instance until deinit.
final class PickedPhoto: Transferable, Sendable {
    let content: ImportContent
    let suggestedName: String?
    let fallbackCaptureDate: Date?

    init(content: ImportContent, suggestedName: String?, fallbackCaptureDate: Date? = nil) {
        self.content = content
        self.suggestedName = suggestedName
        self.fallbackCaptureDate = fallbackCaptureDate
    }

    deinit {
        if case let .video(file) = content {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    func prepareForImport() async throws -> (name: String, content: ImportContent) {
        switch content {
        case let .image(bytes):
            let captured = PhotoImportName.captureDate(bytes)
            let (data, suffix) = try PhotoImportName.readable(bytes)
            let name = PhotoImportName.make(
                suggested: suggestedName,
                captured: captured ?? PhotoImportName.captureDate(data) ?? fallbackCaptureDate,
                hash: VisionInspector.contentHash(data),
                suffix: suffix
            )
            return (name, .image(data))
        case let .video(file):
            let hash = try await VisionInspector.contentHash(fileURL: file)
            let name = PhotoImportName.make(
                suggested: suggestedName,
                captured: fallbackCaptureDate,
                hash: hash,
                suffix: file.pathExtension.lowercased()
            )
            return (name, .video(file))
        }
    }

    static func copyVideo(from source: URL) throws -> PickedPhoto {
        guard Sources.isVideo(Sources.suffix(of: source.lastPathComponent)) else {
            throw StudioError.message("This clip format is not supported. Export an MP4 or MOV file from Photos.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let target = directory.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: target)
            return PickedPhoto(content: .video(target), suggestedName: source.lastPathComponent)
        } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try PickedPhoto.copyVideo(from: received.file)
        }
        FileRepresentation(importedContentType: .image) { received in
            try PickedPhoto(
                content: .image(Data(contentsOf: received.file)), suggestedName: received.file.lastPathComponent
            )
        }
        DataRepresentation(importedContentType: .image) { data in
            PickedPhoto(content: .image(data), suggestedName: nil)
        }
    }
}

enum PhotoImportName {
    static func make(suggested: String?, captured: Date?, hash: String, suffix: String) -> String {
        let stem: String = if let readable = suggested.flatMap(readableStem) {
            readable
        } else if let captured {
            (Sources.isVideo("." + suffix) ? "clip-" : "photo-") + dateStem(captured)
        } else {
            Sources.isVideo("." + suffix) ? "clip" : "photo"
        }
        return "\(stem)-\(hash.prefix(8)).\(suffix)"
    }

    static func readable(_ data: Data) throws -> (Data, String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).map({ UTType($0 as String) }) ?? nil else {
            throw StudioError.message("This photo could not be read. Export it from Photos and import the file.")
        }
        if let suffix = type.preferredFilenameExtension?.lowercased(),
           Sources.imageSuffixes.contains("." + suffix) {
            return (data, suffix == "jpeg" ? "jpg" : suffix)
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw StudioError.message("This photo could not be converted to JPEG.") }
        CGImageDestinationAddImageFromSource(
            destination, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("This photo could not be converted to JPEG.")
        }
        return (output as Data, "jpg")
    }

    static func captureDate(_ data: Data) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        guard let text = exif?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? tiff?[kCGImagePropertyTIFFDateTime] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }

    static func dateStem(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func readableStem(_ name: String) -> String? {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(stem.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        guard !cleaned.isEmpty, UUID(uuidString: cleaned) == nil else { return nil }
        return String(cleaned.prefix(60))
    }
}

struct PhotoLibrarySmartAlbumEntry: Sendable {
    let id: String
    let title: String?
    let fallbackTitle: String
    let systemImage: String
    let assetCount: Int
}

enum PhotoLibraryCollectionNode: Sendable {
    case album(id: String, title: String?, assetCount: Int, systemImage: String)
    case folder(id: String, title: String?, children: [PhotoLibraryCollectionNode])
}

enum PhotoLibraryCatalogBuilder {
    static func build(
        smartAlbums: [PhotoLibrarySmartAlbumEntry],
        userNodes: [PhotoLibraryCollectionNode]
    ) -> PhotoLibraryCatalog {
        var seenSmart: Set<String> = []
        let mappedSmart = smartAlbums.compactMap { entry -> PhotoLibraryAlbum? in
            guard entry.assetCount > 0, seenSmart.insert(entry.id).inserted else { return nil }
            return PhotoLibraryAlbum(
                id: entry.id,
                title: normalizedTitle(entry.title, fallback: entry.fallbackTitle),
                kind: .smartAlbum,
                systemImage: entry.systemImage,
                assetCount: entry.assetCount
            )
        }
        var seenUser: Set<String> = []
        return PhotoLibraryCatalog(
            smartAlbums: mappedSmart,
            userItems: mapUserNodes(userNodes, seen: &seenUser)
        )
    }

    private static func mapUserNodes(
        _ nodes: [PhotoLibraryCollectionNode],
        seen: inout Set<String>
    ) -> [PhotoLibraryAlbum] {
        nodes.compactMap { node in
            switch node {
            case let .album(id, title, assetCount, systemImage):
                guard seen.insert(id).inserted else { return nil }
                return PhotoLibraryAlbum(
                    id: id,
                    title: normalizedTitle(title, fallback: "Untitled album"),
                    kind: .userAlbum,
                    systemImage: systemImage,
                    assetCount: max(0, assetCount)
                )
            case let .folder(id, title, children):
                guard seen.insert(id).inserted else { return nil }
                let mapped = mapUserNodes(children, seen: &seen)
                return PhotoLibraryAlbum(
                    id: id,
                    title: normalizedTitle(title, fallback: "Untitled folder"),
                    kind: .folder,
                    systemImage: "folder",
                    assetCount: mapped.reduce(0) { $0 + $1.assetCount },
                    children: mapped
                )
            }
        }
    }

    private static func normalizedTitle(_ raw: String?, fallback: String) -> String {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return fallback
        }
        return trimmed
    }
}

typealias PhotoLibraryFaceRecognizer = @Sendable ([URL], [String: URL]) async throws -> FaceRecognitionBatch

struct PhotoLibraryFaceMatchResult: Equatable, Sendable {
    let trigger: String
    let matchedScores: [String: Float]
    let scannedCount: Int
    let referenceWarnings: [String]
}

enum PhotoLibraryFaceMatcher {
    static func match(
        assets: [PhotoLibraryAsset],
        trigger: String,
        referenceURL: URL,
        client: any PhotoLibraryClient,
        recognize: PhotoLibraryFaceRecognizer,
        chunkSize: Int = 12,
        onProgress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PhotoLibraryFaceMatchResult {
        guard !assets.isEmpty else {
            return PhotoLibraryFaceMatchResult(
                trigger: trigger, matchedScores: [:], scannedCount: 0, referenceWarnings: []
            )
        }
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-Faces-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let size = max(1, chunkSize)
        var matchedScores: [String: Float] = [:]
        var referenceWarnings: [String] = []
        await onProgress?(0, assets.count)

        for start in stride(from: 0, to: assets.count, by: size) {
            try Task.checkCancellation()
            let end = min(start + size, assets.count)
            let chunk = Array(assets[start ..< end])
            var fileToAssetID: [String: String] = [:]
            var chunkURLs: [URL] = []
            for (offset, asset) in chunk.enumerated() {
                try Task.checkCancellation()
                guard let cgImage = await client.thumbnail(for: asset.id, maxPixels: 512),
                      let jpeg = encodeJPEG(cgImage) else { continue }
                let fileName = "thumb-\(start + offset).jpg"
                let fileURL = tempDirectory.appendingPathComponent(fileName)
                try jpeg.write(to: fileURL)
                fileToAssetID[fileName] = asset.id
                chunkURLs.append(fileURL)
            }
            defer {
                for url in chunkURLs {
                    try? FileManager.default.removeItem(at: url)
                }
            }
            if !chunkURLs.isEmpty {
                let batch = try await recognize(chunkURLs, [trigger: referenceURL])
                if referenceWarnings.isEmpty, let warnings = batch.referenceWarnings[trigger] {
                    referenceWarnings = warnings
                }
                for (fileName, result) in batch.samples {
                    guard let assetID = fileToAssetID[fileName] else { continue }
                    let best = result.faces
                        .compactMap(\.match)
                        .filter { $0.trigger == trigger }
                        .map(\.similarity)
                        .max()
                    if let best { matchedScores[assetID] = best }
                }
            }
            await onProgress?(end, assets.count)
        }
        return PhotoLibraryFaceMatchResult(
            trigger: trigger,
            matchedScores: matchedScores,
            scannedCount: assets.count,
            referenceWarnings: referenceWarnings
        )
    }

    private static func encodeJPEG(_ image: CGImage) -> Data? {
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        CGImageDestinationAddImage(
            destination, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else { return nil }
        return output as Data
    }
}

@MainActor @Observable
final class ApplePhotosBrowserModel {
    static let privacyPhotosURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
    )!

    let client: any PhotoLibraryClient
    var authorization: PhotoLibraryAuthorization
    var catalog = PhotoLibraryCatalog(smartAlbums: [], userItems: [])
    var selectedAlbumID: String?
    var assets: [PhotoLibraryAsset] = []
    var mediaFilter: PhotoLibraryMediaFilter = .all
    var selectedAssetIDs: Set<String> = []
    var loadingCatalog = false
    var loadingAssets = false
    var errorMessage: String?

    var faceMatchTrigger: String?
    var faceMatchScores: [String: Float] = [:]
    var faceMatchOnly = false
    var matchingFaces = false
    var faceMatchCompleted = 0
    var faceMatchTotal = 0
    var faceMatchMessage: String?
    var faceMatchError: String?

    @ObservationIgnored private var faceMatchTask: Task<Void, Never>?
    @ObservationIgnored private var cachedAssetIDs: [String] = []
    @ObservationIgnored private let thumbnailCache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 300
        return cache
    }()

    init(client: any PhotoLibraryClient) {
        self.client = client
        authorization = client.authorizationStatus()
    }

    var selectedAlbum: PhotoLibraryAlbum? {
        selectedAlbumID.flatMap { catalog.album(id: $0) }
    }

    var filteredAssets: [PhotoLibraryAsset] {
        let byType = assets.filter { $0.matches(mediaFilter) }
        guard faceMatchOnly, faceMatchTrigger != nil else { return byType }
        return byType
            .filter { faceMatchScores[$0.id] != nil }
            .sorted { (faceMatchScores[$0.id] ?? 0) > (faceMatchScores[$1.id] ?? 0) }
    }

    var selectedAssetsInOrder: [PhotoLibraryAsset] {
        assets.filter { selectedAssetIDs.contains($0.id) }
    }

    var allVisibleSelected: Bool {
        !filteredAssets.isEmpty && filteredAssets.allSatisfy { selectedAssetIDs.contains($0.id) }
    }

    var canImport: Bool {
        !selectedAssetsInOrder.isEmpty
    }

    func loadIfAuthorized() async {
        authorization = client.authorizationStatus()
        guard authorization.canBrowse else { return }
        await loadCatalog()
    }

    func requestAccess() async {
        authorization = await client.requestAuthorization()
        guard authorization.canBrowse else { return }
        await loadCatalog()
    }

    func loadCatalog() async {
        loadingCatalog = true
        errorMessage = nil
        defer { loadingCatalog = false }
        do {
            let loaded = try await client.fetchCatalog()
            catalog = loaded
            let targetID = selectedAlbumID.flatMap { loaded.album(id: $0)?.id } ?? loaded.defaultAlbum?.id
            if let targetID {
                await selectAlbum(targetID)
            } else {
                selectedAlbumID = nil
                assets = []
                selectedAssetIDs = []
            }
        } catch is CancellationError {
            return
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func selectAlbum(_ albumID: String) async {
        guard catalog.album(id: albumID) != nil else { return }
        cancelFaceMatch()
        clearFaceMatch()
        selectedAlbumID = albumID
        selectedAssetIDs = []
        errorMessage = nil
        loadingAssets = true
        stopAlbumCaching()
        defer { loadingAssets = false }
        do {
            let loaded = try await client.fetchAssets(in: albumID)
            guard selectedAlbumID == albumID else { return }
            assets = loaded
            let preheatIDs = Array(loaded.prefix(60).map(\.id))
            cachedAssetIDs = preheatIDs
            client.startCachingThumbnails(for: preheatIDs, maxPixels: 320)
        } catch is CancellationError {
            return
        } catch {
            errorMessage = StudioSession.describe(error)
        }
    }

    func toggleSelection(for assetID: String) {
        if selectedAssetIDs.contains(assetID) {
            selectedAssetIDs.remove(assetID)
        } else {
            selectedAssetIDs.insert(assetID)
        }
    }

    func selectAllVisible() {
        for asset in filteredAssets {
            selectedAssetIDs.insert(asset.id)
        }
    }

    func clearSelection() {
        selectedAssetIDs.removeAll()
    }

    func cachedThumbnail(for assetID: String) -> NSImage? {
        thumbnailCache.object(forKey: assetID as NSString)
    }

    func loadThumbnail(for assetID: String, maxPixels: Int = 320) async -> NSImage? {
        if let existing = cachedThumbnail(for: assetID) { return existing }
        guard let cgImage = await client.thumbnail(for: assetID, maxPixels: maxPixels) else { return nil }
        let image = NSImage(cgImage: cgImage, size: NSSize(width: cgImage.width, height: cgImage.height))
        thumbnailCache.setObject(image, forKey: assetID as NSString)
        return image
    }

    func startFaceMatch(
        trigger: String,
        referenceURL: URL,
        recognize: @escaping PhotoLibraryFaceRecognizer
    ) {
        cancelFaceMatch()
        faceMatchTask = Task {
            await matchFaces(trigger: trigger, referenceURL: referenceURL, recognize: recognize)
        }
    }

    func matchFaces(
        trigger: String,
        referenceURL: URL,
        recognize: @escaping PhotoLibraryFaceRecognizer
    ) async {
        let targets = assets.filter { $0.matches(mediaFilter) }
        guard !targets.isEmpty else {
            faceMatchMessage = "No items in this view to scan for \(trigger)."
            return
        }
        matchingFaces = true
        faceMatchTrigger = trigger
        faceMatchScores = [:]
        faceMatchOnly = false
        faceMatchCompleted = 0
        faceMatchTotal = targets.count
        faceMatchError = nil
        faceMatchMessage = nil
        defer { matchingFaces = false }
        do {
            let result = try await PhotoLibraryFaceMatcher.match(
                assets: targets,
                trigger: trigger,
                referenceURL: referenceURL,
                client: client,
                recognize: recognize,
                onProgress: { [weak self] done, total in
                    self?.faceMatchCompleted = done
                    self?.faceMatchTotal = total
                }
            )
            try Task.checkCancellation()
            faceMatchScores = result.matchedScores
            let count = result.matchedScores.count
            faceMatchOnly = count > 0
            faceMatchMessage = count == 0
                ? "No clear matches for \(trigger) among \(result.scannedCount) items."
                : "\(count) of \(result.scannedCount) items matched \(trigger)."
        } catch is CancellationError {
            faceMatchMessage = "Face matching cancelled."
        } catch {
            faceMatchError = StudioSession.describe(error)
        }
    }

    func cancelFaceMatch() {
        faceMatchTask?.cancel()
        faceMatchTask = nil
        matchingFaces = false
    }

    func clearFaceMatch() {
        faceMatchTrigger = nil
        faceMatchScores = [:]
        faceMatchOnly = false
        faceMatchCompleted = 0
        faceMatchTotal = 0
        faceMatchMessage = nil
        faceMatchError = nil
    }

    func cleanup() {
        cancelFaceMatch()
        stopAlbumCaching()
        client.stopCachingAllThumbnails()
    }

    private func stopAlbumCaching() {
        guard !cachedAssetIDs.isEmpty else { return }
        client.stopCachingThumbnails(for: cachedAssetIDs, maxPixels: 320)
        cachedAssetIDs = []
    }
}
