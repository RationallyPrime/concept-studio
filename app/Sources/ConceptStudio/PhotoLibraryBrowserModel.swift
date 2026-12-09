import AppKit
import Foundation
import Observation

@MainActor @Observable
final class ApplePhotosBrowserModel {
    static let privacyPhotosURL = URL(
        string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos"
    )!

    let client: any PhotoLibraryClient
    var authorization: PhotoLibraryAuthorization
    var catalog = PhotoLibraryCatalog(smartAlbums: [], userItems: [])
    private(set) var selectedAlbum: PhotoLibraryAlbum?
    private(set) var loadedAlbum: PhotoLibraryAlbum?
    private(set) var assets: [PhotoLibraryAsset] = []
    var mediaFilter: PhotoLibraryMediaFilter = .all
    var selectedAssetIDs: Set<String> = []
    var errorMessage: String?

    var faceMatchTrigger: String?
    private(set) var faceMatch: PhotoLibraryFaceMatchResult?
    var faceMatchOnly = false
    var faceMatchCompleted = 0
    var faceMatchTotal = 0
    var faceMatchMessage: String?
    var faceMatchError: String?

    private var catalogLoadTask: Task<Void, Never>?
    private var albumLoadTask: Task<Void, Never>?
    private var faceMatchTask: Task<Void, Never>?
    @ObservationIgnored private var isDismissed = false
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

    var loadingCatalog: Bool {
        catalogLoadTask != nil
    }

    var loadingAssets: Bool {
        albumLoadTask != nil
    }

    var matchingFaces: Bool {
        faceMatchTask != nil
    }

    var filteredAssets: [PhotoLibraryAsset] {
        let byType = assets.filter { $0.matches(mediaFilter) }
        guard faceMatchOnly, let scores = faceMatch?.matchedScores else { return byType }
        return byType.filter { scores[$0.id] != nil }.sorted { (scores[$0.id] ?? 0) > (scores[$1.id] ?? 0) }
    }

    var allVisibleSelected: Bool {
        let visible = filteredAssets
        return !visible.isEmpty && visible.allSatisfy { selectedAssetIDs.contains($0.id) }
    }

    func importPayload() -> (assets: [PhotoLibraryAsset], albumTitle: String)? {
        guard let loadedAlbum else { return nil }
        let chosen = assets.filter { selectedAssetIDs.contains($0.id) }
        return chosen.isEmpty ? nil : (chosen, loadedAlbum.title)
    }

    func loadIfAuthorized() async {
        authorization = client.authorizationStatus()
        await loadCatalog()
    }

    func requestAccess() async {
        authorization = await client.requestAuthorization()
        await loadCatalog()
    }

    private func loadCatalog() async {
        guard authorization.canBrowse, !isDismissed else { return }
        catalogLoadTask?.cancel()
        errorMessage = nil
        let task = Task {
            defer { if !Task.isCancelled { catalogLoadTask = nil } }
            do {
                let loaded = try await client.fetchCatalog()
                try Task.checkCancellation()
                catalog = loaded
                let album = selectedAlbum.flatMap { loaded.album(id: $0.id) } ?? loaded.defaultAlbum
                await loadAlbum(album)?.value
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { errorMessage = StudioSession.describe(error) }
            }
        }
        catalogLoadTask = task
        await task.value
    }

    @discardableResult
    func selectAlbum(_ id: String) -> Task<Void, Never>? {
        guard !isDismissed, let album = catalog.album(id: id) else { return nil }
        return loadAlbum(album)
    }

    private func loadAlbum(_ album: PhotoLibraryAlbum?) -> Task<Void, Never>? {
        albumLoadTask?.cancel()
        albumLoadTask = nil
        if !cachedAssetIDs.isEmpty {
            client.stopCachingThumbnails(for: cachedAssetIDs, maxPixels: Self.tilePixels)
            cachedAssetIDs.removeAll()
        }
        clearFaceMatch()
        selectedAlbum = album
        loadedAlbum = nil
        assets = []
        selectedAssetIDs.removeAll()
        errorMessage = nil
        guard let album else { return nil }
        let task = Task {
            defer { if !Task.isCancelled { albumLoadTask = nil } }
            do {
                let loaded = try await client.fetchAssets(in: album.id)
                try Task.checkCancellation()
                loadedAlbum = album
                assets = loaded
                cachedAssetIDs = loaded.prefix(60).map(\.id)
                client.startCachingThumbnails(for: cachedAssetIDs, maxPixels: Self.tilePixels)
            } catch {
                if !Task.isCancelled, !(error is CancellationError) { errorMessage = StudioSession.describe(error) }
            }
        }
        albumLoadTask = task
        return task
    }

    func toggleSelection(for assetID: String) {
        guard loadedAlbum != nil else { return }
        if !selectedAssetIDs.insert(assetID).inserted { selectedAssetIDs.remove(assetID) }
    }

    func selectAllVisible() {
        selectedAssetIDs.formUnion(filteredAssets.map(\.id))
    }

    private static let tilePixels = 320

    func loadThumbnail(for assetID: String) async -> NSImage? {
        if let existing = thumbnailCache.object(forKey: assetID as NSString) { return existing }
        guard let bitmap = await client.thumbnail(for: assetID, maxPixels: Self.tilePixels) else { return nil }
        let image = NSImage(cgImage: bitmap, size: NSSize(width: bitmap.width, height: bitmap.height))
        thumbnailCache.setObject(image, forKey: assetID as NSString)
        return image
    }

    @discardableResult
    func startFaceMatch(
        trigger: String,
        referenceURL: URL,
        scanClient: PhotoLibraryFaceScanClient,
        chunkSize: Int = 12
    ) -> Task<Void, Never>? {
        guard loadedAlbum != nil, !isDismissed else { return nil }
        let targets = assets.filter { $0.matches(mediaFilter) }
        guard !targets.isEmpty else {
            cancelFaceMatch(showCancelledMessage: false)
            faceMatchMessage = "No items in this view to scan for \(trigger)."
            return nil
        }
        clearFaceMatch()
        faceMatchTrigger = trigger
        faceMatchTotal = targets.count
        let task = Task {
            defer { if !Task.isCancelled { faceMatchTask = nil } }
            do {
                let result = try await PhotoLibraryFaceMatcher.match(
                    assets: targets, trigger: trigger, referenceURL: referenceURL, client: client,
                    scanClient: scanClient, chunkSize: chunkSize,
                    onProgress: { [weak self] done in
                        if !Task.isCancelled { self?.faceMatchCompleted = done }
                    }
                )
                try Task.checkCancellation()
                faceMatch = result
                faceMatchOnly = !result.matchedScores.isEmpty
                faceMatchMessage = result.message
            } catch {
                guard !Task.isCancelled else { return }
                if error is CancellationError {
                    faceMatchMessage = "Face matching cancelled."
                } else {
                    faceMatchError = StudioSession.describe(error)
                }
            }
        }
        faceMatchTask = task
        return task
    }

    func cancelFaceMatch(showCancelledMessage: Bool = true) {
        if showCancelledMessage, matchingFaces, !isDismissed { faceMatchMessage = "Face matching cancelled." }
        faceMatchTask?.cancel()
        faceMatchTask = nil
    }

    func clearFaceMatch() {
        cancelFaceMatch(showCancelledMessage: false)
        faceMatchTrigger = nil
        faceMatch = nil
        faceMatchOnly = false
        faceMatchCompleted = 0
        faceMatchTotal = 0
        faceMatchMessage = nil
        faceMatchError = nil
    }

    func cleanup() {
        isDismissed = true
        catalogLoadTask?.cancel()
        catalogLoadTask = nil
        _ = loadAlbum(nil)
        client.stopCachingAllThumbnails()
    }
}
