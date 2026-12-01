import ConceptCore
import Foundation
import os
import Photos
import UniformTypeIdentifiers

extension LivePhotoLibraryClient {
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

    private func exportImage(_ asset: PHAsset) async throws -> PickedPhoto? {
        let suggestedName = Self.preferredResource(for: asset, types: [.fullSizePhoto, .photo])?.originalFilename
        let options = PHImageRequestOptions()
        options.version = .current
        options.isNetworkAccessAllowed = true
        options.isSynchronous = false
        let manager = PHImageManager.default()
        let data = try await PhotoRequestGate<Data>.run(
            cancel: { manager.cancelImageRequest($0) },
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
        let destination = try PickedPhoto.videoDestination(named: filename, captured: asset.creationDate)
        guard FileManager.default.createFile(atPath: destination.file.path, contents: nil) else {
            throw StudioError.message("Could not create a temporary file for this Apple Photos clip.")
        }
        let writer = try LockedFileWriter(url: destination.file)
        defer { writer.close() }
        let options = PHAssetResourceRequestOptions()
        options.isNetworkAccessAllowed = true
        let manager = PHAssetResourceManager.default()
        try await PhotoRequestGate<Void>.run(
            cancel: {
                writer.close()
                manager.cancelDataRequest($0)
            },
            start: { finish in
                manager.requestData(
                    for: resource, options: options, dataReceivedHandler: { writer.write($0) },
                    completionHandler: { error in
                        let writeError = writer.close()
                        if let error = error ?? writeError {
                            finish(.failure(error))
                        } else {
                            finish(.success(()))
                        }
                    }
                )
            }
        )
        return destination.photo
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

final class PhotoRequestGate<Value: Sendable>: Sendable {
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
        start: @escaping (@escaping @Sendable (Result<Value, any Error>) -> Void) -> Int32
    ) async throws -> Value {
        let gate = PhotoRequestGate(cancel: cancel)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                guard gate.arm(continuation) else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                let id = start { gate.finish(with: $0) }
                gate.setRequestID(id)
            }
        } onCancel: {
            gate.cancelAndResume()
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

    private func cancelAndResume() {
        let outcome = state.withLock { current -> (Int32, CheckedContinuation<Value, any Error>?) in
            current.cancelled = true
            let continuation = current.continuation
            current.continuation = nil
            return (current.requestID, continuation)
        }
        if outcome.0 != 0 { cancel(outcome.0) }
        outcome.1?.resume(throwing: CancellationError())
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

    @discardableResult
    func close() -> (any Error)? {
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
