import CoreGraphics
import Dispatch
import Foundation
import Vision

/// Follows a drawn part through the take with the Mac's own object tracker. No model is downloaded or rented.
enum RepairMaskTracker {
    /// The tracker reports about 0.75 on a clear subject and under 0.1 once another actor covers it.
    private static let confidence: Float = 0.6
    private static let queue = DispatchQueue(label: "ConceptStudio.RepairMaskTracker", qos: .userInitiated)

    /// Boxes in source pixels for the frames in order, ending before the first one where the part is lost.
    static func follow(
        _ box: CGRect, from source: Int, through frames: [Int], size: CGSize,
        picture: @escaping @Sendable (Int) async throws -> CGImage
    ) async throws -> [CGRect] {
        let sequence = Sequence(box: box, size: size)
        let start = try await picture(source)
        // The tracker tightens its first box. Settle it on the drawn frame, so that this is not read as movement.
        var settled = box
        for _ in 0 ..< 4 {
            guard let next = try await sequence.advance(start) else { return [] }
            settled = next
        }
        var boxes: [CGRect] = []
        for frame in frames {
            try Task.checkCancellation()
            guard let found = try await sequence.advance(picture(frame)) else { break }
            let scale = CGSize(width: found.width / settled.width, height: found.height / settled.height)
            let moved = CGRect(
                x: found.midX + (box.minX - settled.midX) * scale.width,
                y: found.midY + (box.minY - settled.midY) * scale.height,
                width: box.width * scale.width, height: box.height * scale.height
            )
            guard moved.intersects(CGRect(origin: .zero, size: size)) else { break }
            boxes.append(moved)
        }
        return boxes
    }

    /// Follow every part that still has frames waiting. The result is whole or the call throws.
    static func follow(_ mask: RepairMask, movie: URL, media: TakeMedia) async throws -> RepairMask {
        let size = CGSize(width: mask.width, height: mask.height)
        func carry(_ region: RepairMaskRegion) async throws -> RepairMaskRegion {
            var region = region
            for span in region.spans(in: mask.frames) {
                let box = RepairMaskRegion.bounds(region.drawn[span.source] ?? [])
                let boxes = try await follow(box, from: span.source, through: span.frames, size: size) { frame in
                    try await picture(of: frame, in: movie, media: media)
                }
                region.follow(span, boxes: boxes)
            }
            return region
        }
        var result = mask
        if mask.prepared == nil { result.change = try await carry(mask.change) }
        for index in mask.protected.indices {
            result.protected[index] = try await carry(mask.protected[index])
        }
        return result
    }

    static func picture(of frame: Int, in movie: URL, media: TakeMedia) async throws -> CGImage {
        try await MediaEditor.frame(
            url: movie, at: media.time(ofFrame: frame), pixels: max(media.width, media.height)
        ).image
    }

    /// Vision works synchronously and can wait for its own workers, so it stays on one queue.
    private final class Sequence: @unchecked Sendable {
        private let handler = VNSequenceRequestHandler()
        private let request: VNTrackObjectRequest
        private let size: CGSize

        init(box: CGRect, size: CGSize) {
            self.size = size
            request = VNTrackObjectRequest(detectedObjectObservation: .init(boundingBox: CGRect(
                x: box.minX / size.width, y: 1 - box.maxY / size.height,
                width: box.width / size.width, height: box.height / size.height
            )))
            request.trackingLevel = .accurate
        }

        func advance(_ image: CGImage) async throws -> CGRect? {
            try await withCheckedThrowingContinuation { continuation in
                RepairMaskTracker.queue.async { [self] in
                    continuation.resume(with: Result { try step(image) })
                }
            }
        }

        private func step(_ image: CGImage) throws -> CGRect? {
            try handler.perform([request], on: image)
            guard let found = request.results?.first as? VNDetectedObjectObservation,
                  found.confidence >= RepairMaskTracker.confidence,
                  found.boundingBox.width > 0, found.boundingBox.height > 0 else { return nil }
            request.inputObservation = found
            let box = found.boundingBox
            return CGRect(
                x: box.minX * size.width, y: (1 - box.maxY) * size.height,
                width: box.width * size.width, height: box.height * size.height
            )
        }
    }
}
