import AppKit
import ConceptCore
import CoreGraphics
import Foundation
import os
import Photos
import UniformTypeIdentifiers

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

enum PhotoLibraryMediaType: String, Equatable, Sendable {
    case image, video
}

enum PhotoLibraryAlbumKind: String, Equatable, Sendable {
    case smartAlbum, userAlbum, folder
}

struct PhotoLibraryAlbum: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let kind: PhotoLibraryAlbumKind
    let systemImage: String
    let assetCount: Int
    var children: [PhotoLibraryAlbum] = []

    var isFolder: Bool {
        kind == .folder
    }

    var optionalChildren: [PhotoLibraryAlbum]? {
        children.isEmpty ? nil : children
    }

    func flattenedAlbums() -> [PhotoLibraryAlbum] {
        isFolder ? children.flatMap { $0.flattenedAlbums() } : [self]
    }

    func album(id targetID: String) -> PhotoLibraryAlbum? {
        if id == targetID, !isFolder { return self }
        for child in children {
            if let found = child.album(id: targetID) { return found }
        }
        return nil
    }
}

struct PhotoLibraryCatalog: Equatable, Sendable {
    let smartAlbums: [PhotoLibraryAlbum]
    let userItems: [PhotoLibraryAlbum]

    var defaultAlbum: PhotoLibraryAlbum? {
        smartAlbums.first ?? userItems.lazy.flatMap { $0.flattenedAlbums() }.first
    }

    var isEmpty: Bool {
        smartAlbums.isEmpty && userItems.isEmpty
    }

    func album(id: String) -> PhotoLibraryAlbum? {
        if let found = smartAlbums.first(where: { $0.id == id }) { return found }
        for item in userItems {
            if let found = item.album(id: id) { return found }
        }
        return nil
    }
}

struct PhotoLibraryAsset: Identifiable, Hashable, Sendable {
    let id: String
    let mediaType: PhotoLibraryMediaType
    let pixelWidth: Int
    let pixelHeight: Int
    var creationDate: Date?
    var duration: TimeInterval = 0
    var isFavorite = false
    var originalFilename: String?

    func matches(_ filter: PhotoLibraryMediaFilter) -> Bool {
        switch filter {
        case .all: true
        case .photos: mediaType == .image
        case .videos: mediaType == .video
        }
    }

    var formattedDuration: String? {
        guard mediaType == .video, duration.isFinite, duration > 0 else { return nil }
        let totalSeconds = Int(duration.rounded())
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    var dimensionsLabel: String {
        "\(pixelWidth) × \(pixelHeight)"
    }

    var accessibilityDescription: String {
        var parts = [mediaType == .video ? "Video clip" : "Photo"]
        if let formattedDuration { parts.append(formattedDuration) }
        if let creationDate { parts.append(creationDate.formatted(date: .abbreviated, time: .omitted)) }
        if pixelWidth > 0, pixelHeight > 0 { parts.append("\(pixelWidth) by \(pixelHeight)") }
        if isFavorite { parts.append("favorite") }
        return parts.joined(separator: ", ")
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
            let countOptions = Self.mediaFetchOptions(sorted: false)
            var smartEntries: [PhotoLibrarySmartAlbumEntry] = []
            for spec in Self.smartAlbumSpecs {
                try Task.checkCancellation()
                let result = PHAssetCollection.fetchAssetCollections(
                    with: .smartAlbum, subtype: spec.subtype, options: nil
                )
                result.enumerateObjects { collection, _, stop in
                    if Task.isCancelled { stop.pointee = true; return }
                    smartEntries.append(PhotoLibrarySmartAlbumEntry(
                        id: collection.localIdentifier,
                        title: collection.localizedTitle,
                        fallbackTitle: spec.fallbackTitle,
                        systemImage: spec.systemImage,
                        assetCount: PHAsset.fetchAssets(in: collection, options: countOptions).count
                    ))
                }
            }
            try Task.checkCancellation()
            var userNodes = Self.collectNodes(
                from: PHCollection.fetchTopLevelUserCollections(with: nil),
                countOptions: countOptions
            )
            try Task.checkCancellation()
            let shared = PHAssetCollection.fetchAssetCollections(
                with: .album, subtype: .albumCloudShared, options: nil
            )
            shared.enumerateObjects { collection, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                let count = PHAsset.fetchAssets(in: collection, options: countOptions).count
                guard count > 0 else { return }
                userNodes.append(.album(
                    id: collection.localIdentifier,
                    title: collection.localizedTitle,
                    assetCount: count,
                    systemImage: "icloud"
                ))
            }
            try Task.checkCancellation()
            return PhotoLibraryCatalogBuilder.build(smartAlbums: smartEntries, userNodes: userNodes)
        }
    }

    func fetchAssets(in albumID: String) async throws -> [PhotoLibraryAsset] {
        try await Self.runOffMain {
            guard let collection = PHAssetCollection.fetchAssetCollections(
                withLocalIdentifiers: [albumID], options: nil
            ).firstObject else { return [] }
            let result = PHAsset.fetchAssets(in: collection, options: Self.mediaFetchOptions(sorted: true))
            var assets: [PhotoLibraryAsset] = []
            assets.reserveCapacity(result.count)
            result.enumerateObjects { asset, _, stop in
                if Task.isCancelled { stop.pointee = true; return }
                let mediaType: PhotoLibraryMediaType
                switch asset.mediaType {
                case .image: mediaType = .image
                case .video: mediaType = .video
                default: return
                }
                assets.append(PhotoLibraryAsset(
                    id: asset.localIdentifier,
                    mediaType: mediaType,
                    pixelWidth: asset.pixelWidth,
                    pixelHeight: asset.pixelHeight,
                    creationDate: asset.creationDate,
                    duration: asset.duration,
                    isFavorite: asset.isFavorite
                ))
            }
            try Task.checkCancellation()
            return assets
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
            onCancelResult: .success(nil),
            start: { finish in
                manager.requestImage(
                    for: asset, targetSize: targetSize, contentMode: .aspectFit, options: options
                ) { image, _ in
                    finish(.success(image?.cgImage(forProposedRect: nil, context: nil, hints: nil)))
                }
            }
        )
    }

    func exportAsset(_ asset: PhotoLibraryAsset) async throws -> PickedPhoto? {
        try Task.checkCancellation()
        guard let phAsset = PHAsset.fetchAssets(withLocalIdentifiers: [asset.id], options: nil).firstObject else {
            return nil
        }
        switch phAsset.mediaType {
        case .image: return try await exportImage(phAsset)
        case .video: return try await exportVideo(phAsset)
        default: return nil
        }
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
        let assets = Self.fetchPHAssets(ids: assetIDs)
        guard !assets.isEmpty else { return }
        let size = CGSize(width: maxPixels, height: maxPixels)
        let options = Self.thumbnailRequestOptions()
        if start {
            imageManager.startCachingImages(for: assets, targetSize: size, contentMode: .aspectFit, options: options)
        } else {
            imageManager.stopCachingImages(for: assets, targetSize: size, contentMode: .aspectFit, options: options)
        }
    }

    private func exportImage(_ asset: PHAsset) async throws -> PickedPhoto? {
        let suggestedName = Self.preferredResource(for: asset, types: [.fullSizePhoto, .photo])?.originalFilename
        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        let manager = PHImageManager.default()
        let data = try await PhotoRequestGate<Data>.run(
            cancel: { manager.cancelImageRequest($0) },
            onCancelResult: .failure(CancellationError()),
            start: { finish in
                manager.requestImageDataAndOrientation(for: asset, options: options) { data, _, _, info in
                    if (info?[PHImageCancelledKey] as? Bool) == true {
                        finish(.failure(CancellationError()))
                    } else if let error = info?[PHImageErrorKey] as? Error {
                        finish(.failure(error))
                    } else if let data {
                        finish(.success(data))
                    } else {
                        finish(.failure(StudioError.message("This photo could not be downloaded from Apple Photos.")))
                    }
                }
            }
        )
        return PickedPhoto(
            content: .image(data),
            suggestedName: suggestedName,
            fallbackCaptureDate: asset.creationDate
        )
    }

    private func exportVideo(_ asset: PHAsset) async throws -> PickedPhoto? {
        guard let resource = Self.preferredResource(for: asset, types: [.fullSizeVideo, .video]) else {
            throw StudioError.message("This clip could not be read from Apple Photos.")
        }
        let filename = Self.resolvedVideoFilename(for: resource)
        guard Sources.isVideo(Sources.suffix(of: filename).lowercased()) else {
            throw StudioError.message("This clip format is not supported. Export an MP4 or MOV file from Photos.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(filename)
        guard FileManager.default.createFile(atPath: target.path, contents: nil) else {
            try? FileManager.default.removeItem(at: directory)
            throw StudioError.message("Could not create a temporary file for this Apple Photos clip.")
        }
        let writer: LockedFileWriter
        do { writer = try LockedFileWriter(url: target) } catch {
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let resourceManager = PHAssetResourceManager.default()
        do {
            try await PhotoRequestGate<Void>.run(
                cancel: {
                    writer.close()
                    resourceManager.cancelDataRequest($0)
                },
                onCancelResult: .failure(CancellationError()),
                start: { finish in
                    resourceManager.requestData(
                        for: resource,
                        options: options,
                        dataReceivedHandler: { writer.write($0) },
                        completionHandler: { error in
                            let writeError = writer.closeAndTakeError()
                            if let error {
                                finish(.failure(error))
                            } else if let writeError {
                                finish(.failure(writeError))
                            } else {
                                finish(.success(()))
                            }
                        }
                    )
                }
            )
            return PickedPhoto(
                content: .video(target),
                suggestedName: filename,
                fallbackCaptureDate: asset.creationDate
            )
        } catch {
            writer.close()
            try? FileManager.default.removeItem(at: directory)
            throw error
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

    private static func collectNodes(
        from result: PHFetchResult<PHCollection>,
        countOptions: PHFetchOptions
    ) -> [PhotoLibraryCollectionNode] {
        var nodes: [PhotoLibraryCollectionNode] = []
        result.enumerateObjects { collection, _, stop in
            if Task.isCancelled { stop.pointee = true; return }
            if let album = collection as? PHAssetCollection {
                let count = PHAsset.fetchAssets(in: album, options: countOptions).count
                nodes.append(.album(
                    id: album.localIdentifier,
                    title: album.localizedTitle,
                    assetCount: count,
                    systemImage: "photo.on.rectangle.angled"
                ))
            } else if let folder = collection as? PHCollectionList {
                let children = collectNodes(
                    from: PHCollection.fetchCollections(in: folder, options: nil),
                    countOptions: countOptions
                )
                nodes.append(.folder(id: folder.localIdentifier, title: folder.localizedTitle, children: children))
            }
        }
        return nodes
    }

    private static func fetchPHAssets(ids: [String]) -> [PHAsset] {
        guard !ids.isEmpty else { return [] }
        let result = PHAsset.fetchAssets(withLocalIdentifiers: ids, options: nil)
        var assets: [PHAsset] = []
        assets.reserveCapacity(result.count)
        result.enumerateObjects { asset, _, _ in assets.append(asset) }
        return assets
    }

    private static func preferredResource(for asset: PHAsset, types: [PHAssetResourceType]) -> PHAssetResource? {
        let resources = PHAssetResource.assetResources(for: asset)
        for type in types {
            if let match = resources.first(where: { $0.type == type }) { return match }
        }
        return resources.first
    }

    private static func resolvedVideoFilename(for resource: PHAssetResource) -> String {
        let raw = resource.originalFilename
        if Sources.isVideo(Sources.suffix(of: raw).lowercased()) { return raw }
        if let utType = UTType(resource.uniformTypeIdentifier),
           let ext = utType.preferredFilenameExtension?.lowercased(),
           Sources.isVideo("." + ext) {
            let stem = URL(fileURLWithPath: raw).deletingPathExtension().lastPathComponent
            return "\(stem.isEmpty ? "clip" : stem).\(ext)"
        }
        return raw
    }
}

private final class PhotoRequestGate<Value: Sendable>: Sendable {
    private struct State {
        var requestID: Int32 = 0
        var cancelled = false
        var continuation: CheckedContinuation<Value, any Error>?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let cancel: @Sendable (Int32) -> Void

    private init(cancel: @escaping @Sendable (Int32) -> Void) {
        self.cancel = cancel
    }

    static func run(
        cancel: @escaping @Sendable (Int32) -> Void,
        onCancelResult: Result<Value, any Error>,
        start: @escaping (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Int32
    ) async throws -> Value {
        let gate = PhotoRequestGate(cancel: cancel)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.arm(continuation) else {
                    continuation.resume(with: onCancelResult)
                    return
                }
                let id = start { gate.finish(with: $0) }
                gate.setRequestID(id)
            }
        } onCancel: {
            gate.cancelAndResume(with: onCancelResult)
        }
    }

    private func arm(_ continuation: CheckedContinuation<Value, any Error>) -> Bool {
        state.withLock { current in
            guard !current.cancelled else { return false }
            current.continuation = continuation
            return true
        }
    }

    private func setRequestID(_ id: Int32) {
        let cancelNow = state.withLock { current -> Bool in
            current.requestID = id
            return current.cancelled && id != 0
        }
        if cancelNow { cancel(id) }
    }

    private func finish(with result: Result<Value, any Error>) {
        let pending = state.withLock { current -> CheckedContinuation<Value, any Error>? in
            let continuation = current.continuation
            current.continuation = nil
            return continuation
        }
        pending?.resume(with: result)
    }

    private func cancelAndResume(with result: Result<Value, any Error>) {
        let outcome = state.withLock { current -> (Int32, CheckedContinuation<Value, any Error>?) in
            current.cancelled = true
            let continuation = current.continuation
            current.continuation = nil
            return (current.requestID, continuation)
        }
        if outcome.0 != 0 { cancel(outcome.0) }
        outcome.1?.resume(with: result)
    }
}

private final class LockedFileWriter: @unchecked Sendable {
    private let lock = NSLock()
    private var handle: FileHandle?
    private var writeError: (any Error)?

    init(url: URL) throws {
        handle = try FileHandle(forWritingTo: url)
    }

    func write(_ data: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard let handle, writeError == nil else { return }
        do { try handle.write(contentsOf: data) } catch { writeError = error }
    }

    func close() {
        lock.lock()
        defer { lock.unlock() }
        try? handle?.close()
        handle = nil
    }

    func closeAndTakeError() -> (any Error)? {
        lock.lock()
        defer { lock.unlock() }
        if let handle {
            do {
                try handle.close()
            } catch {
                if writeError == nil { writeError = error }
            }
            self.handle = nil
        }
        return writeError
    }
}
