import AppKit
import CoreGraphics
import Foundation
import Photos

enum PhotoLibraryAuthorization: String, Equatable, Sendable {
    case notDetermined, restricted, denied, authorized, limited

    var canBrowse: Bool {
        self == .authorized || self == .limited
    }

    init(_ status: PHAuthorizationStatus) {
        switch status {
        case .notDetermined: self = .notDetermined
        case .restricted: self = .restricted
        case .denied: self = .denied
        case .authorized: self = .authorized
        case .limited: self = .limited
        @unknown default: self = .denied
        }
    }
}

protocol PhotoLibraryClient: Sendable {
    func authorizationStatus() -> PhotoLibraryAuthorization
    func requestAuthorization() async -> PhotoLibraryAuthorization
    func fetchCatalog() async throws -> PhotoLibraryCatalog
    func fetchAssets(in albumID: String) async throws -> [PhotoLibraryAsset]
    func thumbnail(for assetID: String, maxPixels: Int) async -> CGImage?
    func exportAsset(_ asset: PhotoLibraryAsset) async throws -> PickedPhoto?
    func startCachingThumbnails(for assetIDs: [String], maxPixels: Int)
    func stopCachingThumbnails(for assetIDs: [String], maxPixels: Int)
    func stopCachingAllThumbnails()
}

extension PhotoLibraryClient {
    func startCachingThumbnails(for _: [String], maxPixels _: Int) {}
    func stopCachingThumbnails(for _: [String], maxPixels _: Int) {}
    func stopCachingAllThumbnails() {}
}

final class LivePhotoLibraryClient: PhotoLibraryClient, Sendable {
    private struct SmartAlbumSpec {
        let subtype: PHAssetCollectionSubtype
        let fallbackTitle: String
        let systemImage: String
    }

    private static let smartAlbumSpecs: [SmartAlbumSpec] = [
        SmartAlbumSpec(subtype: .smartAlbumUserLibrary, fallbackTitle: "Recents", systemImage: "clock"),
        SmartAlbumSpec(subtype: .smartAlbumFavorites, fallbackTitle: "Favorites", systemImage: "heart"),
        SmartAlbumSpec(subtype: .smartAlbumSelfPortraits, fallbackTitle: "Selfies", systemImage: "person.crop.square"),
        SmartAlbumSpec(subtype: .smartAlbumVideos, fallbackTitle: "Videos", systemImage: "video"),
        SmartAlbumSpec(subtype: .smartAlbumScreenshots, fallbackTitle: "Screenshots", systemImage: "camera.viewfinder"),
    ]

    private let imageManager = PHCachingImageManager()

    func authorizationStatus() -> PhotoLibraryAuthorization {
        PhotoLibraryAuthorization(PHPhotoLibrary.authorizationStatus(for: .readWrite))
    }

    func requestAuthorization() async -> PhotoLibraryAuthorization {
        await PhotoLibraryAuthorization(PHPhotoLibrary.requestAuthorization(for: .readWrite))
    }

    func fetchCatalog() async throws -> PhotoLibraryCatalog {
        try await Self.runOffMain {
            let options = Self.mediaFetchOptions(sorted: false)
            let smart = try Self.smartAlbumSpecs.flatMap { spec in
                let collections = PHAssetCollection.fetchAssetCollections(
                    with: .smartAlbum, subtype: spec.subtype, options: nil
                )
                return try Self.compactMap(collections) { collection in
                    PhotoLibraryAlbum(
                        id: collection.localIdentifier, title: collection.localizedTitle,
                        systemImage: spec.systemImage,
                        assetCount: PHAsset.fetchAssets(in: collection, options: options).count,
                        fallbackTitle: spec.fallbackTitle
                    )
                }
            }
            let user = try Self.userAlbums(PHCollection.fetchTopLevelUserCollections(with: nil), options: options)
            let shared = PHAssetCollection.fetchAssetCollections(with: .album, subtype: .albumCloudShared, options: nil)
            let sharedAlbums = try Self.compactMap(shared) { collection -> PhotoLibraryAlbum? in
                let count = PHAsset.fetchAssets(in: collection, options: options).count
                guard count > 0 else { return nil }
                return PhotoLibraryAlbum(
                    id: collection.localIdentifier,
                    title: collection.localizedTitle,
                    systemImage: "icloud",
                    assetCount: count
                )
            }
            return PhotoLibraryCatalog(smartAlbums: smart, userItems: user + sharedAlbums)
        }
    }

    func fetchAssets(in albumID: String) async throws -> [PhotoLibraryAsset] {
        try await Self.runOffMain {
            guard let collection = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumID], options: nil
            ).firstObject else { return [] }
            let result = PHAsset.fetchAssets(in: collection, options: Self.mediaFetchOptions(sorted: true))
            return try Self.compactMap(result) { asset in
                let mediaType: PhotoLibraryMediaType
                switch asset.mediaType {
                case .image: mediaType = .image
                case .video: mediaType = .video
                default: return nil
                }
                return PhotoLibraryAsset(
                    id: asset.localIdentifier, mediaType: mediaType,
                    pixelWidth: asset.pixelWidth, pixelHeight: asset.pixelHeight, creationDate: asset.creationDate,
                    duration: asset.duration, isFavorite: asset.isFavorite
                )
            }
        }
    }

    func thumbnail(for assetID: String, maxPixels: Int) async -> CGImage? {
        guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [assetID], options: nil).firstObject else {
            return nil
        }
        let targetSize = CGSize(width: maxPixels, height: maxPixels)
        let options = Self.thumbnailRequestOptions()
        let manager = imageManager
        // PHImageManager may omit resultHandler after cancelImageRequest; resume once from whichever fires first.
        return try? await PhotoRequestGate<CGImage?>.run(
            cancel: { manager.cancelImageRequest($0) },
            start: { finish in
                manager.requestImage(
                    for: asset, targetSize: targetSize, contentMode: .aspectFit, options: options
                ) { image, _ in
                    finish(.success(image?.cgImage(forProposedRect: nil, context: nil, hints: nil)))
                }
            }
        )
    }

    func startCachingThumbnails(for assetIDs: [String], maxPixels: Int) {
        updateThumbnailCache(for: assetIDs, maxPixels: maxPixels, start: true)
    }

    func stopCachingThumbnails(for assetIDs: [String], maxPixels: Int) {
        updateThumbnailCache(for: assetIDs, maxPixels: maxPixels, start: false)
    }

    func stopCachingAllThumbnails() {
        imageManager.stopCachingImagesForAllAssets()
    }

    private func updateThumbnailCache(for assetIDs: [String], maxPixels: Int, start: Bool) {
        guard !assetIDs.isEmpty else { return }
        let fetched = PHAsset.fetchAssets(withLocalIdentifiers: assetIDs, options: nil)
        let assets = fetched.objects(at: IndexSet(integersIn: 0 ..< fetched.count))
        guard !assets.isEmpty else { return }
        let size = CGSize(width: maxPixels, height: maxPixels)
        let options = Self.thumbnailRequestOptions()
        if start {
            imageManager.startCachingImages(for: assets, targetSize: size, contentMode: .aspectFit, options: options)
        } else {
            imageManager.stopCachingImages(for: assets, targetSize: size, contentMode: .aspectFit, options: options)
        }
    }

    private static func runOffMain<T: Sendable>(
        _ work: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let task = Task.detached(priority: .userInitiated) {
            try Task.checkCancellation()
            return try work()
        }
        return try await withTaskCancellationHandler {
            try await task.value
        } onCancel: {
            task.cancel()
        }
    }

    private static func mediaFetchOptions(sorted: Bool) -> PHFetchOptions {
        let options = PHFetchOptions()
        options.predicate = NSPredicate(
            format: "mediaType == %d || mediaType == %d",
            PHAssetMediaType.image.rawValue,
            PHAssetMediaType.video.rawValue
        )
        if sorted { options.sortDescriptors = [NSSortDescriptor(key: "creationDate", ascending: false)] }
        return options
    }

    private static func thumbnailRequestOptions() -> PHImageRequestOptions {
        let options = PHImageRequestOptions()
        options.deliveryMode = .highQualityFormat
        options.resizeMode = .fast
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        return options
    }

    private static func compactMap<Item: AnyObject, Output>(
        _ result: PHFetchResult<Item>, _ transform: (Item) throws -> Output?
    ) throws -> [Output] {
        try (0 ..< result.count).compactMap { index in
            try Task.checkCancellation()
            return try transform(result.object(at: index))
        }
    }

    private static func userAlbums(
        _ collections: PHFetchResult<PHCollection>, options: PHFetchOptions
    ) throws -> [PhotoLibraryAlbum] {
        try compactMap(collections) { collection in
            if let album = collection as? PHAssetCollection {
                return PhotoLibraryAlbum(
                    id: album.localIdentifier, title: album.localizedTitle, systemImage: "photo.on.rectangle.angled",
                    assetCount: PHAsset.fetchAssets(in: album, options: options).count
                )
            }
            guard let folder = collection as? PHCollectionList else { return nil }
            return try PhotoLibraryAlbum(
                folderID: folder.localIdentifier, title: folder.localizedTitle,
                children: userAlbums(PHCollection.fetchCollections(in: folder, options: nil), options: options)
            )
        }
    }
}
