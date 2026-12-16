import ConceptCore
import CoreGraphics
import Foundation
import PrevisCore

enum ShotFrameEndpoint: String, CaseIterable {
    case first = "First frame"
    case last = "Last frame"

    var branch: H3CockpitGraph.Branch {
        self == .first ? .startFrame : .endFrame
    }
}

enum ShotFrameSource: Codable, Hashable {
    case none, blockout, picture(String), previousShot
}

enum PreviousShotFrame: Equatable {
    case unavailable(String)
    case chosen(shotID: ShotID, takeID: UUID)

    init(scene: PrevisScene, shotID: ShotID, edit: SceneEdit) {
        guard let index = scene.shots.firstIndex(where: { $0.id == shotID }), index > 0 else {
            self = .unavailable("This is the first shot in the scene.")
            return
        }
        let previous = scene.shots[index - 1].id
        guard let id = edit.chosenTakeByShot[previous].flatMap(UUID.init(uuidString:)) else {
            self = .unavailable("The previous shot has no chosen take.")
            return
        }
        self = .chosen(shotID: previous, takeID: id)
    }

    var unavailableReason: String? {
        if case let .unavailable(reason) = self { return reason }
        return nil
    }
}

extension ProductionProject {
    func importFramePicture(_ url: URL, receipt: PictureReceipt? = nil) throws -> ShotFrameSource {
        _ = try MediaEditor.orientedImage(Data(contentsOf: url))
        let input = try retainTakeInput(url, role: "picture", slot: "picture", sourceID: nil, socket: nil)
        if let receipt = receipt ?? PictureReceipt.read(url) {
            try receipt.write(beside: directory.appendingPathComponent(input.retainedPath))
        }
        return .picture(input.retainedPath)
    }

    /// Keeps an accepted picture as a shot key, with the rehearsal frame it was made from.
    func keepFramePicture(
        _ picture: GeneratedPicture, staging: PictureReceipt.Staging?
    ) throws -> ShotFrameSource {
        var receipt = picture.receipt
        receipt.staging = staging
        return try picture.withFile { try importFramePicture($0, receipt: receipt) }
    }

    func frameStaging(_ source: ShotFrameSource) -> PictureReceipt.Staging? {
        guard case let .picture(path) = source,
              let url = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory) else { return nil }
        return PictureReceipt.read(url)?.staging
    }

    /// Preview and freeze resolve the same source at the current shot canvas size.
    func externalFrame(
        _ source: ShotFrameSource, scene: PrevisScene, shot: Shot
    ) async throws -> (image: CGImage, sourceID: String)? {
        let image: CGImage
        let sourceID: String
        switch source {
        case .none, .blockout: return nil
        case let .picture(path):
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: path, in: directory) else {
                throw StudioError.message("Replace the missing frame picture.")
            }
            image = try MediaEditor.orientedImage(Data(contentsOf: url))
            sourceID = path
        case .previousShot:
            let previous = try PreviousShotFrame(scene: scene, shotID: shot.id, edit: edit(for: scene.id))
            switch previous {
            case let .chosen(previousID, takeID):
                let receipt = try take(sceneID: scene.id, shotID: previousID, id: takeID)
                guard let output = receipt.completedMovie, let media = output.media else {
                    throw StudioError.message("This take has no delivered movie for this shot.")
                }
                let url = try reviewMovieURL(output, sceneID: scene.id, shotID: previousID, takeID: takeID)
                let timeline = try await MediaEditor.videoTimeline(url: url)
                guard let last = timeline.times.last, timeline.times.count == media.frameCount else {
                    throw StudioError
                        .message("The movie length has changed since delivery. Restore the original output.")
                }
                image = try await MediaEditor.frame(url: url, at: last, pixels: 0).image
                sourceID = "\(scene.id)/\(previousID)/\(takeID.uuidString)"
            case let .unavailable(reason):
                throw StudioError.message(reason)
            }
        }
        return try (Self.cover(image, canvas: shot.canvas.pixelSize), sourceID)
    }

    /// Blockout renders at its target size. Imported media instead covers the current shot canvas.
    private static func cover(_ image: CGImage, canvas: PixelSize) throws -> CGImage {
        let width = Double(canvas.width), height = Double(canvas.height)
        let scale = max(width / Double(image.width), height / Double(image.height))
        let size = CGSize(width: Double(image.width) * scale, height: Double(image.height) * scale)
        let fitError = StudioError.message("The frame could not be fitted to the shot canvas.")
        guard let space = CGColorSpace(name: CGColorSpace.sRGB),
              let context = CGContext(
                  data: nil, width: canvas.width, height: canvas.height, bitsPerComponent: 8, bytesPerRow: 0,
                  space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ) else { throw fitError }
        // The exported key is opaque sRGB. Preview transparent input against the same black backing.
        context.setFillColor(gray: 0, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(image, in: CGRect(
            x: (width - size.width) / 2, y: (height - size.height) / 2, width: size.width, height: size.height
        ))
        guard let result = context.makeImage() else { throw fitError }
        return result
    }
}
