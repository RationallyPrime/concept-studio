import AVFoundation
import CoreVideo
import Foundation
import PrevisCore

/// Puts the kept part of a movie over another picture or movie. Pictures are 8-bit BGRA from the top left,
/// and coverage is straight alpha: 255 keeps the movie's own pixel, 0 takes the new one.
public enum PerformanceComposite {
    public enum Backdrop: Sendable {
        case still(CGImage)
        case movie(URL)
    }

    /// Mixes light, with both pictures stored in the same curve. Fully kept and fully replaced pixels are copied, never
    /// recalculated.
    public static func blend(_ kept: Data, over backdrop: Data, coverage: Data, curve: Curve) throws -> Data {
        guard kept.count == backdrop.count, kept.count == coverage.count * 4 else {
            throw ShotsMediaError("The picture, new set and mask are different sizes.")
        }
        let light = curve.light
        var result = kept
        result.withUnsafeMutableBytes { (out: UnsafeMutableRawBufferPointer) in
            backdrop.withUnsafeBytes { (below: UnsafeRawBufferPointer) in
                coverage.withUnsafeBytes { (mask: UnsafeRawBufferPointer) in
                    for pixel in 0 ..< mask.count where mask[pixel] != 255 {
                        let alpha = Float(mask[pixel]) / 255
                        for byte in pixel * 4 ..< pixel * 4 + 3 {
                            out[byte] = mask[pixel] == 0 ? below[byte]
                                : curve.stored(alpha * light[Int(out[byte])] + (1 - alpha) * light[Int(below[byte])])
                        }
                    }
                }
            }
        }
        return result
    }

    /// How a movie stores light. H3 takes are tagged sRGB and most other standard movies BT.709.
    public enum Curve: Sendable, CaseIterable {
        case itu709, sRGB

        /// The light behind each stored value.
        var light: [Float] {
            (0 ... 255).map { value in
                let signal = Float(value) / 255
                switch self {
                case .itu709: return signal < 0.081 ? signal / 4.5 : pow((signal + 0.099) / 1.099, 1 / 0.45)
                case .sRGB: return signal <= 0.04045 ? signal / 12.92 : pow((signal + 0.055) / 1.055, 2.4)
                }
            }
        }

        func stored(_ light: Float) -> UInt8 {
            let signal = switch self {
            case .itu709: light < 0.018 ? light * 4.5 : 1.099 * pow(light, 0.45) - 0.099
            case .sRGB: light <= 0.0031308 ? light * 12.92 : 1.055 * pow(light, 1 / 2.4) - 0.055
            }
            return UInt8((min(max(signal, 0), 1) * 255).rounded())
        }

        /// How the player shows this curve, for putting a frame on screen.
        var colourSpace: CGColorSpace? {
            CGColorSpace(name: self == .itu709 ? CGColorSpace.coreMedia709 : CGColorSpace.sRGB)
        }
    }

    /// The curve a movie is tagged with. One without colour tags is read as BT.709. HDR and wide colour are refused,
    /// because nothing here converts them.
    public static func curve(of movie: URL) async throws -> Curve {
        let asset = AVURLAsset(url: movie)
        var found: Set<Curve> = []
        for track in try await asset.loadTracks(withMediaType: .video) {
            for format in try await track.load(.formatDescriptions) {
                let curve = format.extensions[.transferFunction], gamut = format.extensions[.colorPrimaries]
                let standard = gamut == nil || gamut == .colorPrimaries(.itu_R_709_2)
                if standard, curve == nil || curve == .transferFunction(.itu_R_709_2) {
                    found.insert(.itu709)
                } else if standard, curve == .transferFunction(.sRGB) {
                    found.insert(.sRGB)
                } else {
                    throw ShotsMediaError(
                        "“\(movie.lastPathComponent)” uses HDR or wide colour. Use a standard Rec. 709 copy."
                    )
                }
            }
        }
        guard found.count == 1, let curve = found.first else {
            throw ShotsMediaError("“\(movie.lastPathComponent)” has no single colour setting.")
        }
        return curve
    }

    /// Stored values in one curve, rewritten so they show the same light in another.
    public static func rewritten(_ pixels: Data, from old: Curve, to new: Curve) -> Data {
        guard old != new else { return pixels }
        let values = old.light.map(new.stored)
        var result = pixels
        result.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
            for index in bytes.indices where index % 4 != 3 {
                bytes[index] = values[Int(bytes[index])]
            }
        }
        return result
    }

    /// A still picture, shown with the same light in the take's curve.
    public static func pixels(of image: CGImage, width: Int, height: Int, curve: Curve) throws -> Data {
        try rewritten(drawn(image, width: width, height: height), from: .sRGB, to: curve)
    }

    /// A frame's stored values. The frame grabber labels every movie alike, so converting by its label shifts them.
    public static func pixels(ofFrame image: CGImage, width: Int, height: Int) throws -> Data {
        guard let space = CGColorSpace(name: CGColorSpace.sRGB), let stored = image.copy(colorSpace: space) else {
            throw ShotsMediaError("The movie’s frame could not be read.")
        }
        return try drawn(stored, width: width, height: height)
    }

    /// Fills the frame from the middle of a picture of any shape, in sRGB. A transparent picture would leave a hole.
    private static func drawn(_ image: CGImage, width: Int, height: Int) throws -> Data {
        var bytes = Data(count: width * height * 4)
        let drawn = bytes.withUnsafeMutableBytes { (buffer: UnsafeMutableRawBufferPointer) -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB), let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: space,
                bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ) else { return false }
            context.interpolationQuality = .high
            let scale = max(CGFloat(width) / CGFloat(image.width), CGFloat(height) / CGFloat(image.height))
            let size = CGSize(width: CGFloat(image.width) * scale, height: CGFloat(image.height) * scale)
            context.draw(image, in: CGRect(
                x: (CGFloat(width) - size.width) / 2, y: (CGFloat(height) - size.height) / 2,
                width: size.width, height: size.height
            ))
            return true
        }
        guard drawn else { throw ShotsMediaError("The new set could not be drawn at \(width) × \(height).") }
        guard stride(from: 3, to: bytes.count, by: 4).allSatisfy({ bytes[$0] >= 254 }) else {
            throw ShotsMediaError("The new set has transparent parts. Choose a picture without transparency.")
        }
        return bytes
    }

    public static func image(_ pixels: Data, width: Int, height: Int, curve: Curve) -> CGImage? {
        guard pixels.count == width * height * 4, let provider = CGDataProvider(data: pixels as CFData),
              let space = curve.colourSpace else { return nil }
        return CGImage(
            width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4, space: space,
            bitmapInfo: CGBitmapInfo(
                rawValue: CGImageAlphaInfo.noneSkipFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
            ),
            provider: provider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
        )
    }

    /// Writes a 24 fps ProRes movie in the take's own curve, with the original sound's own samples. A partial file
    /// never survives.
    @MainActor public static func write(
        _ movie: URL, over backdrop: Backdrop, width: Int, height: Int, frameCount: Int, to url: URL,
        progress: ((Int) -> Void)? = nil,
        coverage: @escaping @Sendable (Int) throws -> Data
    ) async throws {
        let curve = try await curve(of: movie)
        let source = try await MovieFrames(movie, width: width, height: height)
        let below: MovieFrames?
        let still: Data
        var belowCurve = curve
        switch backdrop {
        case let .still(image):
            below = nil
            still = try await Task.detached { try pixels(of: image, width: width, height: height, curve: curve) }.value
        case let .movie(url):
            belowCurve = try await self.curve(of: url)
            below = try await MovieFrames(url, width: width, height: height)
            still = Data()
        }
        let silent = url.deletingLastPathComponent().appendingPathComponent("silent-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: silent) }
        try await VideoWriter.write(
            to: silent, size: PixelSize(width: width, height: height), frameCount: frameCount, codec: .proRes422HQ,
            transfer: curve == .sRGB ? AVVideoTransferFunction_IEC_sRGB : AVVideoTransferFunction_ITU_R_709_2,
            progress: progress
        ) { buffer, index in
            let kept = try await source.next()
            let under = try await below?.next() ?? still
            let mixed = try await Task.detached { [belowCurve] in
                let set = rewritten(under, from: belowCurve, to: curve)
                return try blend(kept, over: set, coverage: coverage(index), curve: curve)
            }.value
            try copy(mixed, into: buffer, width: width, height: height)
        }
        guard try await source.isFinished() else {
            throw ShotsMediaError("The take has more frames than its receipt. Nothing was saved.")
        }
        try await attachSound(of: movie, to: silent, output: url)
    }

    private static func copy(_ pixels: Data, into buffer: CVPixelBuffer, width: Int, height: Int) throws {
        guard CVPixelBufferLockBaseAddress(buffer, []) == kCVReturnSuccess else {
            throw ShotsMediaError("The finished frame could not be written.")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw ShotsMediaError("The finished frame could not be written.")
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        pixels.withUnsafeBytes { (source: UnsafeRawBufferPointer) in
            for row in 0 ..< height {
                base.advanced(by: row * stride)
                    .copyMemory(from: source.baseAddress! + row * width * 4, byteCount: width * 4)
            }
        }
    }

    private static func attachSound(of movie: URL, to silent: URL, output: URL) async throws {
        let original = AVURLAsset(url: movie), picture = AVURLAsset(url: silent)
        defer { withExtendedLifetime((original, picture)) {} }
        let composition = AVMutableComposition()
        let tracks = try await picture.loadTracks(withMediaType: .video) + original.loadTracks(withMediaType: .audio)
        let end = try await picture.load(.duration)
        for source in tracks {
            guard let track = composition.addMutableTrack(
                withMediaType: source.mediaType, preferredTrackID: kCMPersistentTrackID_Invalid
            ) else { throw ShotsMediaError("The take’s sound could not be attached.") }
            let range = try await source.load(.timeRange)
            let kept = range.intersection(CMTimeRange(start: .zero, end: end))
            try track.insertTimeRange(kept, of: source, at: kept.start)
        }
        guard let session = AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ) else { throw ShotsMediaError("The take’s sound could not be attached.") }
        do {
            try await session.export(to: output, as: .mov)
            try Task.checkCancellation()
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }
}

/// Decodes a movie in order. `AVAssetReader` blocks, so it runs on its own queue and not on Swift's shared threads.
private actor MovieFrames {
    private let queue: DispatchSerialQueue
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let asset: AVURLAsset
    private let width: Int
    private let height: Int

    nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }

    init(_ movie: URL, width: Int, height: Int) async throws {
        queue = DispatchSerialQueue(label: "ConceptStudio.MovieFrames", qos: .userInitiated)
        asset = AVURLAsset(url: movie)
        self.width = width
        self.height = height
        let tracks = try await asset.loadTracks(withMediaType: .video)
        guard tracks.count == 1, let track = tracks.first, try await track.load(.preferredTransform).isIdentity else {
            throw ShotsMediaError("Choose a movie with one upright picture track.")
        }
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
        ])
        output.alwaysCopiesSampleData = false
        reader.add(output)
        guard reader.startReading() else {
            throw reader.error ?? ShotsMediaError("The movie could not be read.")
        }
    }

    func next() throws -> Data {
        try Task.checkCancellation()
        guard let buffer = output.copyNextSampleBuffer()?.imageBuffer else {
            throw reader.error ?? ShotsMediaError("The movie ends before the take does.")
        }
        guard CVPixelBufferGetWidth(buffer) == width, CVPixelBufferGetHeight(buffer) == height,
              CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else {
            throw ShotsMediaError("The movie could not be read at \(width) × \(height).")
        }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else {
            throw ShotsMediaError("The movie could not be read.")
        }
        let stride = CVPixelBufferGetBytesPerRow(buffer)
        var pixels = Data(capacity: width * height * 4)
        for row in 0 ..< height {
            pixels.append(base.advanced(by: row * stride).assumingMemoryBound(to: UInt8.self), count: width * 4)
        }
        return pixels
    }

    func isFinished() -> Bool {
        output.copyNextSampleBuffer() == nil && reader.status == .completed
    }
}
