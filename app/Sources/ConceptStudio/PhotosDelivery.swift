import Foundation
import Photos

/// Adds a finished movie to the Photos library. It asks only to add, so nothing in the library is read.
enum PhotosDelivery {
    static func add(_ movie: URL) async throws {
        let access = await PHPhotoLibrary.requestAuthorization(for: .addOnly)
        guard access == .authorized || access == .limited else {
            throw StudioError.message(
                "Let ConceptStudio add to Photos in System Settings › Privacy & Security › Photos, then try again. "
                    + "The exported file is still in its folder."
            )
        }
        try await PHPhotoLibrary.shared().performChanges {
            PHAssetCreationRequest.forAsset().addResource(with: .video, fileURL: movie, options: nil)
        }
    }
}
