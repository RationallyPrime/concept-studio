import AVFoundation
import ConceptCore
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import Synchronization
import UniformTypeIdentifiers

struct VideoInfo: Equatable {
    let duration: Double
    let hasAudio: Bool
    let width: Int
    let height: Int
    let fps: Double
}

struct MediaFrame: Identifiable {
    var id: Double {
        seconds
    }

    let seconds: Double
    let image: CGImage
}

struct MediaSelection: Codable, Equatable {
    var originalName: String
    var crop: CGRect?
    var startSeconds: Double?
    var endSeconds: Double?
    var frameCount: Int?
    var videoWidth: Int?
    var videoHeight: Int?
    var photoEdit: PhotoEditRecord?
}

/// The selected diffusion model's frame geometry; approval never silently snaps or retimes a target.
/// One format per model-table row that trains on video, identified by the row's video caption profile.
struct VideoTrainingFormat: Hashable, Identifiable, Sendable {
    let rawValue: String
    let title: String
    /// The row's short name, for sentences about this format.
    let shortName: String
    let minimumFrames: Int
    let frameStep: Int
    let firstFrames: Int
    let initialFrames: Int
    let fixedFPS: Int?
    let selectsWholeClip: Bool
    let durationChoices: [Int]?

    var id: String {
        rawValue
    }

    /// The formats of the bundled table's video rows, in table order. Rows that share a video caption
    /// profile (LTX-2.3 and LTX-2.5) share one format: the profile is the identity the project stores.
    static var allCases: [VideoTrainingFormat] {
        var seen = Set<String>()
        return ModelTable.shared.models.compactMap(VideoTrainingFormat.init(row:))
            .filter { seen.insert($0.rawValue).inserted }
    }

    static let ltx = named("ltx-2.3")
    static let h3 = named("minimax-h3")

    private static func named(_ id: String) -> VideoTrainingFormat {
        guard let row = ModelTable.shared.row(id: id), let format = VideoTrainingFormat(row: row) else {
            fatalError("The bundled model table has no video row \(id)")
        }
        return format
    }

    init?(row: ModelRow) {
        guard let video = row.video, let profile = row.captions.videoProfile else { return nil }
        rawValue = profile
        title = video.title
        shortName = row.shortName
        minimumFrames = video.minFrames
        frameStep = video.step
        firstFrames = video.first
        initialFrames = video.initialFrames
        fixedFPS = video.fixedFPS
        selectsWholeClip = video.selectWholeClip
        durationChoices = video.durationChoices
    }

    /// The format a project's caption profile calls for: the video row whose profile prefix starts it,
    /// else the first video row.
    init(profile: String) {
        let formats = ModelTable.shared.videoRows
        let row = formats
            .first { $0.captions.profilePrefix.map { prefix in profile.hasPrefix(prefix) } == true } ?? formats.first
        guard let row, let format = VideoTrainingFormat(row: row) else {
            fatalError("The bundled model table has no video model")
        }
        self = format
    }

    var gridDescription: String {
        "\(frameStep)n+\(firstFrames)"
    }

    /// What the editor says about this model's segment lengths and timing, under the model picker.
    var editorIntro: String {
        fixedFPS.map {
            "\(shortName) requires \($0) frames per second and specific segment lengths. "
                + "Approval keeps those exact frames."
        } ?? "\(shortName) supports specific segment lengths. "
            + "Approval keeps the selected frames at their original timing."
    }

    /// The warning for a segment whose frame timing this model cannot use.
    var timingWarning: String {
        fixedFPS.map {
            "This segment does not have constant timing at \($0) frames per second. "
                + "Choose a compatible portion or import a \($0) fps copy; approval never retimes it."
        } ?? "This segment has variable frame timing that \(shortName) cannot preserve. "
            + "Choose a constant-rate portion or import a constant-frame-rate copy."
    }

    var timingRequirement: String {
        fixedFPS.map { "constant timing at \($0) frames per second" } ?? "constant frame timing"
    }

    func maximumFrames(available: Int) -> Int {
        let available = min(available, MediaEditor.maximumVideoFrames)
        guard available >= minimumFrames else { return 0 }
        return minimumFrames + (available - minimumFrames) / frameStep * frameStep
    }

    func accepts(frameCount: Int) -> Bool {
        frameCount >= minimumFrames && frameCount <= MediaEditor.maximumVideoFrames
            && (frameCount - minimumFrames) % frameStep == 0
    }

    func initialSelectionFrames(available: Int) -> Int {
        if selectsWholeClip, accepts(frameCount: available) { return available }
        return min(initialFrames, maximumFrames(available: available))
    }
}

struct VideoTimeline {
    let times: [CMTime]
    let end: CMTime

    func maximumTrainingFrames(format: VideoTrainingFormat = .ltx) -> Int {
        format.maximumFrames(available: times.count)
    }

    func range(startFrame: Int, frameCount: Int, format: VideoTrainingFormat = .ltx) -> CMTimeRange? {
        guard startFrame >= 0, format.accepts(frameCount: frameCount), frameCount <= times.count,
              startFrame <= times.count - frameCount else { return nil }
        let start = times[startFrame]
        let finish = startFrame + frameCount < times.count ? times[startFrame + frameCount] : end
        guard finish > start else { return nil }
        return CMTimeRange(start: start, end: finish)
    }

    /// Both trainers consume uniform positions; a model with a fixed frame rate also requires that cadence.
    func supportsTiming(startFrame: Int, frameCount: Int, format: VideoTrainingFormat = .ltx) -> Bool {
        guard let range = range(startFrame: startFrame, frameCount: frameCount, format: format) else { return false }
        let selected = Array(times[startFrame ..< startFrame + frameCount]) + [range.end]
        let interval = format.fixedFPS.map { 1 / Double($0) } ?? range.duration.seconds / Double(frameCount)
        let containerTick = 1 / Double(selected.map(\.timescale).min() ?? 1)
        // A coarse container tick cannot establish a fixed cadence. In particular, allowing a whole
        // 1/30-second tick would admit 30 fps for a 24 fps model, and 1/24000 would admit 23.976.
        let tolerance = format.fixedFPS == nil ? containerTick : min(containerTick, 0.000001)
        return zip(selected, selected.dropFirst()).allSatisfy {
            abs(($0.1 - $0.0).seconds - interval) <= tolerance
        }
    }
}

enum MediaEditor {
    /// App export bound; each model's final permitted count is derived from its own grid.
    static let maximumVideoFrames = 257
    static let convertibleImageSuffixes: Set<String> = [".heic", ".heif", ".tif", ".tiff"]

    static func isImportableMedia(_ url: URL) -> Bool {
        let suffix = Sources.suffix(of: url.lastPathComponent).lowercased()
        return Sources.mediaSuffixes.contains(suffix) || convertibleImageSuffixes.contains(suffix)
    }

    static func importableFiles(in directory: URL) throws -> [URL] {
        var failure: (any Error)?
        guard let contents = FileManager.default.enumerator(
            at: directory, includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants],
            errorHandler: { _, error in failure = error; return false }
        ) else { throw StudioError.message("This folder could not be read. Choose it again to grant access.") }
        var files: [URL] = []
        for case let file as URL in contents {
            if isImportableMedia(file),
               try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                files.append(file)
            }
        }
        if let failure { throw failure }
        return files.sorted { $0.path < $1.path }
    }

    static func normalizedImport(_ data: Data, name: String) throws -> (data: Data, name: String) {
        let suffix = Sources.suffix(of: name).lowercased()
        guard convertibleImageSuffixes.contains(suffix) else { return (data, name) }
        let image = try orientedImage(data)
        return try (png(image), Sources.stem(of: name) + ".png")
    }

    static func orientedImage(_ data: Data) throws -> CGImage {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: max(width, height),
              ] as CFDictionary) else {
            throw StudioError.message("This image cannot be decoded. Choose another copy.")
        }
        return image
    }

    /// Top-left normalized coordinates in the oriented training image.
    static func cropped(_ data: Data, rectangle: CGRect) throws -> Data {
        guard rectangle.minX >= 0, rectangle.minY >= 0, rectangle.maxX <= 1, rectangle.maxY <= 1,
              rectangle.width > 0, rectangle.height > 0 else {
            throw StudioError.message("Keep the crop inside the image and give it a positive size.")
        }
        let image = try orientedImage(data)
        let pixels = CGRect(
            x: rectangle.minX * Double(image.width), y: rectangle.minY * Double(image.height),
            width: rectangle.width * Double(image.width), height: rectangle.height * Double(image.height)
        ).integral.intersection(CGRect(x: 0, y: 0, width: image.width, height: image.height))
        guard let cropped = image.cropping(to: pixels) else { throw StudioError.message("This crop is too small.") }
        return try png(cropped)
    }

    static func suggestedCrop(face: CGRect) -> CGRect {
        let width = min(1, face.width * 3)
        let height = min(1, face.height * 3)
        return CGRect(
            x: max(0, min(1 - width, face.midX - width / 2)),
            y: max(0, min(1 - height, 1 - face.midY - height / 2)), width: width, height: height
        )
    }

    static func png(_ image: CGImage) throws -> Data {
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil)
        else { throw StudioError.message("The image could not be encoded.") }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination)
        else { throw StudioError.message("The image could not be saved.") }
        return data as Data
    }

    static func videoInfo(url: URL) async throws -> VideoInfo {
        let asset = AVURLAsset(url: url)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0,
              let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StudioError.message("This clip has no readable video track.")
        }
        let size = try await track.load(.naturalSize)
        let transform = try await track.load(.preferredTransform)
        let oriented = size.applying(transform)
        return try await VideoInfo(
            duration: duration, hasAudio: !asset.loadTracks(withMediaType: .audio).isEmpty,
            width: Int(abs(oriented.width)), height: Int(abs(oriented.height)),
            fps: Double(track.load(.nominalFrameRate))
        )
    }

    static func frame(url: URL, seconds: Double, pixels: Int = 1280) async throws -> MediaFrame {
        try await frame(url: url, at: CMTime(seconds: max(0, seconds), preferredTimescale: 600), pixels: pixels)
    }

    static func frame(url: URL, at time: CMTime, pixels: Int) async throws -> MediaFrame {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: pixels, height: pixels)
        generator.requestedTimeToleranceBefore = .zero
        generator.requestedTimeToleranceAfter = .zero
        let result = try await generator.image(at: time)
        try Task.checkCancellation()
        return MediaFrame(seconds: result.actualTime.seconds, image: result.image)
    }

    static func frames(url: URL, count: Int = 5) async throws -> [MediaFrame] {
        let info = try await videoInfo(url: url)
        var result: [MediaFrame] = []
        for index in 0 ..< max(1, count) {
            try Task.checkCancellation()
            let time = max(0, info.duration - max(0.05, 1 / max(1, info.fps)))
                * Double(index) / Double(max(1, count - 1))
            try await result.append(frame(url: url, seconds: time))
        }
        return result
    }

    /// `AVAssetReader` reads synchronously and waits on CoreMedia's own workers. On the three-core CI runner,
    /// three concurrent reads held every cooperative thread and never returned, starving every other task.
    /// Keep the reads off Swift's cooperative executor, as `VisionInspector` does for Vision.
    private static let readerQueue = DispatchQueue(label: "ConceptStudio.MediaReader", qos: .userInitiated)

    /// Read compressed sample timestamps without decoding every frame into a pixel buffer.
    /// Nominal frame rate alone cannot count variable-rate video.
    static func videoTimeline(url: URL) async throws -> VideoTimeline {
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StudioError.message("This clip has no readable video track.")
        }
        let end = try await track.load(.timeRange).end
        let cancelled = Mutex(false)
        let times: [CMTime] = try await withTaskCancellationHandler {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                readerQueue.async {
                    continuation.resume(with: Result {
                        try frameTimes(asset: asset, track: track) {
                            if cancelled.withLock({ $0 }) { throw CancellationError() }
                        }
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
        guard !times.isEmpty, zip(times, times.dropFirst()).allSatisfy({ $0.0 < $0.1 }) else {
            throw StudioError.message("This clip has ambiguous frame times. Choose another copy.")
        }
        return VideoTimeline(times: times, end: end)
    }

    /// Every sample's output presentation time in `track`, sorted. Blocks while reading; call it only on
    /// `readerQueue`.
    private static func frameTimes(
        asset: AVURLAsset, track: AVAssetTrack, checkCancellation: () throws -> Void
    ) throws -> [CMTime] {
        let reader = try AVAssetReader(asset: asset)
        let frames = AVAssetReaderTrackOutput(track: track, outputSettings: nil)
        frames.alwaysCopiesSampleData = false
        guard reader.canAdd(frames) else { throw StudioError.message("This clip's frame times cannot be read.") }
        reader.add(frames)
        guard reader.startReading() else { throw reader.error ?? StudioError.message("This clip cannot be read.") }
        defer { reader.cancelReading() }
        var times: [CMTime] = []
        while let sample = frames.copyNextSampleBuffer() {
            try checkCancellation()
            // Compressed readers also emit zero-sample decoder commands. Output PTS applies
            // the container's edit offset; raw PTS includes the encoder's reordering delay.
            guard CMSampleBufferGetNumSamples(sample) > 0 else { continue }
            let time = CMSampleBufferGetOutputPresentationTimeStamp(sample)
            guard time.isNumeric, time >= .zero else {
                throw StudioError.message("This clip has unreadable frame times. Choose another copy.")
            }
            times.append(time)
        }
        guard reader.status == .completed else {
            throw reader.error ?? StudioError.message("Reading this clip's frame times did not complete.")
        }
        return times.sorted { $0 < $1 }
    }

    /// Fit the full oriented frame into a 32-aligned canvas without cropping its edges.
    static func fittedVideoComposition(url: URL, longEdge: Int) async throws -> AVMutableVideoComposition {
        guard longEdge > 0, longEdge % 32 == 0 else {
            throw StudioError.message("Choose a video size divisible by 32.")
        }
        let asset = AVURLAsset(url: url)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StudioError.message("This clip has no readable video track.")
        }
        let size = try await track.load(.naturalSize)
        let orientation = try await track.load(.preferredTransform)
        let oriented = CGRect(origin: .zero, size: size).applying(orientation)
        guard oriented.width > 0, oriented.height > 0 else {
            throw StudioError.message("This clip has no readable frame dimensions.")
        }
        let scale = min(1, CGFloat(longEdge) / max(oriented.width, oriented.height))
        let width = ceil(oriented.width * scale / 32) * 32
        let height = ceil(oriented.height * scale / 32) * 32
        let transform = orientation
            .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
            .concatenating(CGAffineTransform(scaleX: scale, y: scale))
            .concatenating(CGAffineTransform(
                translationX: (width - oriented.width * scale) / 2,
                y: (height - oriented.height * scale) / 2
            ))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = try await CMTimeRange(start: .zero, duration: asset.load(.duration))
        instruction.layerInstructions = [layer]
        instruction.backgroundColor = CGColor(gray: 0, alpha: 1)
        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        // This native property preserves source variable frame timing; frameDuration is only an empty-edit fallback.
        composition.sourceTrackIDForFrameTiming = track.trackID
        composition.frameDuration = CMTime(value: 1, timescale: 30)
        composition.instructions = [instruction]
        return composition
    }

    /// Export exactly N approved frames on the selected model's grid, without retiming.
    /// Re-encoding avoids keyframe-aligned passthrough extending the selected range.
    static func trim(
        url: URL, startFrame: Int, frameCount: Int, longEdge: Int, output: URL,
        format: VideoTrainingFormat = .ltx
    ) async throws -> (range: CMTimeRange, info: VideoInfo) {
        let timeline = try await videoTimeline(url: url)
        guard let range = timeline.range(startFrame: startFrame, frameCount: frameCount, format: format) else {
            throw StudioError.message(
                "Choose an available \(format.title) segment of \(format.gridDescription) frames, "
                    + "from \(format.minimumFrames) through \(format.maximumFrames(available: maximumVideoFrames))."
            )
        }
        guard timeline.supportsTiming(startFrame: startFrame, frameCount: frameCount, format: format) else {
            throw StudioError.message(
                "\(format.title) requires \(format.timingRequirement). "
                    + "Choose a compatible portion or import a compatible copy; no clip was retimed or replaced."
            )
        }
        guard let export = AVAssetExportSession(
            asset: AVURLAsset(url: url),
            presetName: AVAssetExportPresetHighestQuality
        )
        else { throw StudioError.message("This clip cannot be exported to a training segment.") }
        export.timeRange = range
        export.videoComposition = try await fittedVideoComposition(url: url, longEdge: longEdge)
        do {
            try await export.export(to: output, as: .mp4)
            try Task.checkCancellation()
            let exported = try await videoTimeline(url: output)
            guard exported.times.count == frameCount else {
                throw StudioError.message(
                    "The exported clip did not contain exactly \(frameCount) frames. "
                        + "Choose another start frame or another clip; no target was replaced."
                )
            }
            guard exported.supportsTiming(startFrame: 0, frameCount: frameCount, format: format),
                  abs(exported.end.seconds - range.duration.seconds) < 0.002 else {
                throw StudioError.message(
                    "The exported clip changed its duration or frame timing. "
                        + "Choose another clip; no target was replaced."
                )
            }
            for (index, time) in exported.times.enumerated() {
                let original = timeline.times[startFrame + index] - range.start
                guard abs(time.seconds - original.seconds) < 0.002 else {
                    throw StudioError.message(
                        "The exported clip changed frame timing. "
                            + "Choose another clip; no target was replaced."
                    )
                }
            }
            return try await (range, videoInfo(url: output))
        } catch {
            try? FileManager.default.removeItem(at: output)
            throw error
        }
    }
}
