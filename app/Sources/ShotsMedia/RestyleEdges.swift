import AVFoundation
import CoreImage
import PrevisCore

/// Give the control model the moving contours only. No colour, texture reference or soundtrack.
@MainActor package enum RestyleEdges {
    package static func write(movie: URL, to url: URL, frames: Int, width: Int, height: Int) async throws {
        let asset = AVURLAsset(url: movie)
        guard let track = try await asset.loadTracks(withMediaType: .video).first,
              try await track.load(.preferredTransform).isIdentity else {
            throw ShotsMediaError("Restyle needs an upright source movie.")
        }
        let reader = try AVAssetReader(asset: asset)
        let video = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        reader.add(video)
        guard reader.startReading(), let filter = CIFilter(name: "CICannyEdgeDetector") else {
            throw ShotsMediaError("Could not start the edge guide.")
        }
        defer { reader.cancelReading() }
        let context = CIContext(options: [.cacheIntermediates: false])
        try await VideoWriter.write(
            to: url, size: PixelSize(width: width, height: height), frameCount: frames
        ) { buffer, index in
            try autoreleasepool {
                guard let sample = video.copyNextSampleBuffer(),
                      let pixels = CMSampleBufferGetImageBuffer(sample),
                      CVPixelBufferGetWidth(pixels) == width, CVPixelBufferGetHeight(pixels) == height else {
                    throw ShotsMediaError("Could not read frame \(index + 1) of the chosen take.")
                }
                let input = CIImage(cvPixelBuffer: pixels)
                filter.setValue(input, forKey: kCIInputImageKey)
                guard let edges = filter.outputImage else { throw ShotsMediaError("Could not trace this frame.") }
                context.render(edges.cropped(to: input.extent), to: buffer)
            }
            await Task.yield()
        }
    }
}
