import AppKit
import CoreGraphics
import Foundation
import ImageIO
import Observation
import UniformTypeIdentifiers

enum PhotoLibraryMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all, photos, videos

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .all: "All"
        case .photos: "Photos"
        case .videos: "Videos"
        }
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

struct PhotoLibraryFaceScanClient: Sendable {
    let prepare: @Sendable ([String: URL]) async throws -> PreparedFaceReferences
    let recognizeChunk: @Sendable ([URL], PreparedFaceReferences) async throws -> FaceRecognitionBatch

    static func live(_ recognizer: SFaceRecognizer) -> Self {
        Self(
            prepare: { references in try await recognizer.prepareReferences(references) },
            recognizeChunk: { urls, prepared in try await recognizer.recognize(images: urls, prepared: prepared) }
        )
    }
}

struct PhotoLibraryFaceMatchResult: Equatable, Sendable {
    let trigger: String
    let matchedScores: [String: Float]
    let scoredCount: Int
    let unavailableCount: Int
    let referenceWarnings: [String]
}

enum PhotoLibraryFaceMatcher {
    static func match(
        assets: [PhotoLibraryAsset],
        trigger: String,
        referenceURL: URL,
        client: any PhotoLibraryClient,
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int = 12,
        onProgress: (@MainActor @Sendable (Int, Int) -> Void)? = nil
    ) async throws -> PhotoLibraryFaceMatchResult {
        guard !assets.isEmpty else {
            return PhotoLibraryFaceMatchResult(
                trigger: trigger, matchedScores: [:], scoredCount: 0, unavailableCount: 0, referenceWarnings: []
            )
        }
        let prepared = try await scanClient.prepare([trigger: referenceURL])
        let tempDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-Faces-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDirectory) }

        let size = max(1, chunkSize)
        var matchedScores: [String: Float] = [:]
        var scoredCount = 0
        var unavailableCount = 0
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
                      let jpeg = encodeJPEG(cgImage) else {
                    unavailableCount += 1
                    continue
                }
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
                let batch = try await scanClient.recognizeChunk(chunkURLs, prepared)
                scoredCount += chunkURLs.count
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
            scoredCount: scoredCount,
            unavailableCount: unavailableCount,
            referenceWarnings: prepared.warnings[trigger] ?? []
        )
    }

    static func summaryMessage(for result: PhotoLibraryFaceMatchResult) -> String {
        if result.scoredCount == 0, result.unavailableCount > 0 {
            let noun = result.unavailableCount == 1 ? "item" : "items"
            return "Could not load thumbnails for \(result.unavailableCount) \(noun). "
                + "Check your iCloud connection and try again."
        }
        let scoredNoun = result.scoredCount == 1 ? "item" : "items"
        let unavailableNote = result.unavailableCount > 0 ? " (\(result.unavailableCount) unavailable)" : ""
        let matched = result.matchedScores.count
        if matched == 0 {
            return "No clear matches for \(result.trigger) among \(result.scoredCount) scored \(scoredNoun)"
                + "\(unavailableNote)."
        }
        return "\(matched) of \(result.scoredCount) scored \(scoredNoun) matched \(result.trigger)"
            + "\(unavailableNote)."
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
    private(set) var loadedAlbumID: String?
    private(set) var loadedAlbumTitle: String?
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
    var faceMatchScoredCount = 0
    var faceMatchUnavailableCount = 0
    var faceMatchMessage: String?
    var faceMatchError: String?

    @ObservationIgnored private var isDismissed = false
    @ObservationIgnored private var catalogLoadGeneration = 0
    @ObservationIgnored private var albumLoadGeneration = 0
    @ObservationIgnored private var faceMatchGeneration = 0
    @ObservationIgnored private var catalogLoadTask: Task<Void, Never>?
    @ObservationIgnored private var albumLoadTask: Task<Void, Never>?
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

    var hasCurrentLoadedAlbum: Bool {
        !loadingAssets && loadedAlbumID != nil && loadedAlbumID == selectedAlbumID
    }

    var filteredAssets: [PhotoLibraryAsset] {
        guard hasCurrentLoadedAlbum else { return [] }
        let byType = assets.filter { $0.matches(mediaFilter) }
        guard faceMatchOnly, faceMatchTrigger != nil else { return byType }
        return byType
            .filter { faceMatchScores[$0.id] != nil }
            .sorted { (faceMatchScores[$0.id] ?? 0) > (faceMatchScores[$1.id] ?? 0) }
    }

    var selectedAssetsInOrder: [PhotoLibraryAsset] {
        guard hasCurrentLoadedAlbum else { return [] }
        return assets.filter { selectedAssetIDs.contains($0.id) }
    }

    var allVisibleSelected: Bool {
        !filteredAssets.isEmpty && filteredAssets.allSatisfy { selectedAssetIDs.contains($0.id) }
    }

    var canImport: Bool {
        importPayload() != nil
    }

    func importPayload() -> (assets: [PhotoLibraryAsset], albumTitle: String)? {
        guard hasCurrentLoadedAlbum, let loadedAlbumTitle else { return nil }
        let chosen = selectedAssetsInOrder
        guard !chosen.isEmpty else { return nil }
        return (chosen, loadedAlbumTitle)
    }

    func loadIfAuthorized() async {
        authorization = client.authorizationStatus()
        guard authorization.canBrowse, !isDismissed else { return }
        await loadCatalog()
    }

    func requestAccess() async {
        authorization = await client.requestAuthorization()
        guard authorization.canBrowse, !isDismissed else { return }
        await loadCatalog()
    }

    func loadCatalog() async {
        catalogLoadTask?.cancel()
        catalogLoadGeneration += 1
        let generation = catalogLoadGeneration
        let task = Task {
            await performLoadCatalog(generation: generation)
        }
        catalogLoadTask = task
        await task.value
    }

    func startSelectingAlbum(_ albumID: String) {
        guard let album = catalog.album(id: albumID), !isDismissed else { return }
        albumLoadTask?.cancel()
        cancelFaceMatch(showCancelledMessage: false)
        clearFaceMatch()
        albumLoadGeneration += 1
        let generation = albumLoadGeneration
        selectedAlbumID = album.id
        loadedAlbumID = nil
        loadedAlbumTitle = nil
        assets = []
        selectedAssetIDs = []
        errorMessage = nil
        loadingAssets = true
        stopAlbumCaching()
        albumLoadTask = Task {
            await performSelectAlbum(album, generation: generation)
        }
    }

    func selectAlbum(_ albumID: String) async {
        startSelectingAlbum(albumID)
        await albumLoadTask?.value
    }

    func toggleSelection(for assetID: String) {
        guard hasCurrentLoadedAlbum else { return }
        if selectedAssetIDs.contains(assetID) {
            selectedAssetIDs.remove(assetID)
        } else {
            selectedAssetIDs.insert(assetID)
        }
    }

    func selectAllVisible() {
        guard hasCurrentLoadedAlbum else { return }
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
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int = 12
    ) {
        guard hasCurrentLoadedAlbum, !isDismissed else { return }
        let targets = assets.filter { $0.matches(mediaFilter) }
        guard !targets.isEmpty else {
            cancelFaceMatch(showCancelledMessage: false)
            faceMatchMessage = "No items in this view to scan for \(trigger)."
            return
        }
        cancelFaceMatch(showCancelledMessage: false)
        faceMatchGeneration += 1
        let generation = faceMatchGeneration
        matchingFaces = true
        faceMatchTrigger = trigger
        faceMatchScores = [:]
        faceMatchOnly = false
        faceMatchCompleted = 0
        faceMatchTotal = targets.count
        faceMatchScoredCount = 0
        faceMatchUnavailableCount = 0
        faceMatchError = nil
        faceMatchMessage = nil
        faceMatchTask = Task {
            await performFaceMatch(
                targets: targets,
                trigger: trigger,
                referenceURL: referenceURL,
                scanClient: scanClient,
                chunkSize: chunkSize,
                generation: generation
            )
        }
    }

    func matchFaces(
        trigger: String,
        referenceURL: URL,
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int = 12
    ) async {
        startFaceMatch(trigger: trigger, referenceURL: referenceURL, scanClient: scanClient, chunkSize: chunkSize)
        await faceMatchTask?.value
    }

    func cancelFaceMatch(showCancelledMessage: Bool = true) {
        let wasMatching = matchingFaces
        faceMatchGeneration += 1
        faceMatchTask?.cancel()
        faceMatchTask = nil
        matchingFaces = false
        if showCancelledMessage, wasMatching, !isDismissed {
            faceMatchMessage = "Face matching cancelled."
        }
    }

    func clearFaceMatch() {
        faceMatchTrigger = nil
        faceMatchScores = [:]
        faceMatchOnly = false
        faceMatchCompleted = 0
        faceMatchTotal = 0
        faceMatchScoredCount = 0
        faceMatchUnavailableCount = 0
        faceMatchMessage = nil
        faceMatchError = nil
    }

    func cleanup() {
        isDismissed = true
        catalogLoadGeneration += 1
        albumLoadGeneration += 1
        catalogLoadTask?.cancel()
        catalogLoadTask = nil
        albumLoadTask?.cancel()
        albumLoadTask = nil
        loadingCatalog = false
        loadingAssets = false
        cancelFaceMatch(showCancelledMessage: false)
        stopAlbumCaching()
        client.stopCachingAllThumbnails()
    }

    private func performLoadCatalog(generation: Int) async {
        loadingCatalog = true
        errorMessage = nil
        defer {
            if catalogLoadGeneration == generation { loadingCatalog = false }
        }
        do {
            let loaded = try await client.fetchCatalog()
            guard !Task.isCancelled, !isDismissed, catalogLoadGeneration == generation else { return }
            catalog = loaded
            let targetID = selectedAlbumID.flatMap { loaded.album(id: $0)?.id } ?? loaded.defaultAlbum?.id
            if let targetID {
                await selectAlbum(targetID)
            } else {
                selectedAlbumID = nil
                loadedAlbumID = nil
                loadedAlbumTitle = nil
                assets = []
                selectedAssetIDs = []
            }
        } catch is CancellationError {
            return
        } catch {
            guard !isDismissed, catalogLoadGeneration == generation else { return }
            errorMessage = StudioSession.describe(error)
        }
    }

    private func performSelectAlbum(_ album: PhotoLibraryAlbum, generation: Int) async {
        defer {
            if albumLoadGeneration == generation { loadingAssets = false }
        }
        do {
            let loaded = try await client.fetchAssets(in: album.id)
            guard !Task.isCancelled, !isDismissed, albumLoadGeneration == generation else { return }
            loadedAlbumID = album.id
            loadedAlbumTitle = album.title
            assets = loaded
            selectedAssetIDs = []
            let preheatIDs = Array(loaded.prefix(60).map(\.id))
            cachedAssetIDs = preheatIDs
            client.startCachingThumbnails(for: preheatIDs, maxPixels: 320)
        } catch is CancellationError {
            return
        } catch {
            guard !isDismissed, albumLoadGeneration == generation else { return }
            errorMessage = StudioSession.describe(error)
        }
    }

    private func performFaceMatch(
        targets: [PhotoLibraryAsset],
        trigger: String,
        referenceURL: URL,
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int,
        generation: Int
    ) async {
        defer {
            if faceMatchGeneration == generation { matchingFaces = false }
        }
        do {
            let result = try await PhotoLibraryFaceMatcher.match(
                assets: targets,
                trigger: trigger,
                referenceURL: referenceURL,
                client: client,
                scanClient: scanClient,
                chunkSize: chunkSize,
                onProgress: { [weak self] done, total in
                    guard let self, faceMatchGeneration == generation, !isDismissed else { return }
                    faceMatchCompleted = done
                    faceMatchTotal = total
                }
            )
            guard !Task.isCancelled, !isDismissed, faceMatchGeneration == generation else { return }
            faceMatchScores = result.matchedScores
            faceMatchScoredCount = result.scoredCount
            faceMatchUnavailableCount = result.unavailableCount
            faceMatchOnly = !result.matchedScores.isEmpty
            faceMatchMessage = PhotoLibraryFaceMatcher.summaryMessage(for: result)
        } catch is CancellationError {
            guard !isDismissed, faceMatchGeneration == generation else { return }
            faceMatchMessage = "Face matching cancelled."
        } catch {
            guard !isDismissed, faceMatchGeneration == generation else { return }
            faceMatchError = StudioSession.describe(error)
        }
    }

    private func stopAlbumCaching() {
        guard !cachedAssetIDs.isEmpty else { return }
        client.stopCachingThumbnails(for: cachedAssetIDs, maxPixels: 320)
        cachedAssetIDs = []
    }
}
