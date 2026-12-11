import CoreGraphics
import Foundation
import ImageIO
import ShotsMedia
import UniformTypeIdentifiers

/// Prepares local phone/desktop media before a Runpod serverless RefPack build so typical
/// photo sets, video clips, and voice clips fit within Runpod's ~9 MB inline request limit
/// without altering pod builds or losing orientation, white cutouts, or RefPack fidelity.
enum ServerlessReferenceMediaPrep {
    static let workerImageExtensions: Set<String> = ["png", "jpg", "jpeg", "webp"]
    static let pictureOversampleFactor = 1.5
    static let passthroughImageMaxBytes = 400 * 1024
    static let passthroughVideoMaxBytes = 1024 * 1024
    static let passthroughAudioMaxBytes = 512 * 1024
    static let losslessAudioMaxBytes = 1024 * 1024
    static let defaultJPEGQuality = 0.92
    static let compactJPEGQuality = 0.85
    static let minimumVideoBitrate = 800_000
    static let maximumVideoBitrate = 3_500_000

    static let mediaQueue = DispatchQueue(
        label: "ConceptStudio.ServerlessReferenceMediaPrep",
        qos: .userInitiated
    )

    struct PreparedPayload: Sendable {
        let files: [StagedReferenceInput]
        let manifest: ReferenceAssetManifest
        let workingDirectory: URL?

        func cleanup() {
            guard let workingDirectory else { return }
            try? FileManager.default.removeItem(at: workingDirectory)
        }
    }

    /// Computes a prepared still-image size comfortably above the RefPack target (`oversample`×)
    /// while guaranteeing the worker's `refpack_dims` rounds to the exact same final size as the original.
    static func targetImageDimensions(
        width: Int,
        height: Int,
        megapixels: Double,
        oversample: Double = pictureOversampleFactor
    ) -> (width: Int, height: Int) {
        preparedVisualDimensions(
            width: width,
            height: height,
            megapixels: megapixels,
            shortEdgeCap: H3ReferenceBudget.shared.refpackShortEdgeCap,
            oversample: oversample,
            alignMultiple: 1
        )
    }

    /// Computes a prepared video size close to `refpack_dims` (even dimensions for H.264)
    /// while guaranteeing the worker's second `refpack_dims` pass lands on the exact same size as the original.
    static func targetVideoDimensions(
        width: Int,
        height: Int,
        megapixels: Double
    ) -> (width: Int, height: Int) {
        preparedVisualDimensions(
            width: width,
            height: height,
            megapixels: megapixels,
            shortEdgeCap: nil,
            oversample: 1.0,
            alignMultiple: 2
        )
    }

    private static func preparedVisualDimensions(
        width: Int,
        height: Int,
        megapixels: Double,
        shortEdgeCap: Int?,
        oversample: Double,
        alignMultiple: Int
    ) -> (width: Int, height: Int) {
        guard width > 0, height > 0 else { return (width, height) }
        let workerTarget = ReferenceTokenCalculator.refPackResizeArea(
            width: width, height: height, megapixels: megapixels, shortEdgeCap: shortEdgeCap
        )
        let desiredW = Double(workerTarget.width) * max(1.0, oversample)
        let desiredH = Double(workerTarget.height) * max(1.0, oversample)
        if Double(width) <= desiredW, Double(height) <= desiredH {
            return (width, height)
        }
        func matchesTarget(_ candW: Int, _ candH: Int) -> Bool {
            ReferenceTokenCalculator.refPackResizeArea(
                width: candW, height: candH, megapixels: megapixels, shortEdgeCap: shortEdgeCap
            ) == workerTarget
        }
        func align(_ value: Double, cap: Int) -> Int {
            let m = max(1, alignMultiple)
            let snapped = max(m, Int((value / Double(m)).rounded()) * m)
            return min(cap, snapped)
        }
        if oversample <= 1.0,
           workerTarget.width <= width, workerTarget.height <= height,
           matchesTarget(workerTarget.width, workerTarget.height) {
            return workerTarget
        }
        let baseScale = min(1.0, max(desiredW / Double(width), desiredH / Double(height)))
        for step in 0 ... 40 {
            let scale = min(1.0, baseScale * (1.0 + Double(step) * 0.015))
            let candW = max(alignMultiple, align(Double(width) * scale, cap: width))
            let candH = max(alignMultiple, align(Double(height) * scale, cap: height))
            if matchesTarget(candW, candH) {
                return (candW, candH)
            }
            if scale >= 1.0 { break }
        }
        return (width, height)
    }

    static func prepare(
        files: [StagedReferenceInput],
        manifest: ReferenceAssetManifest,
        maxRequestBytes: Int = RunPodServerless.maxRequestBytes
    ) async throws -> PreparedPayload {
        guard files.count == manifest.sources.count else {
            return PreparedPayload(files: files, manifest: manifest, workingDirectory: nil)
        }
        let workingDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("refpack-serverless-prep-\(UUID().uuidString)", isDirectory: true)
        var createdDir = false
        func ensureWorkingDir() throws -> URL {
            if !createdDir {
                try FileManager.default.createDirectory(at: workingDir, withIntermediateDirectories: true)
                createdDir = true
            }
            return workingDir
        }

        do {
            var (preparedFiles, preparedSources) = try await prepareAllSources(
                files: files,
                manifest: manifest,
                maxRequestBytes: maxRequestBytes,
                workingDirectory: ensureWorkingDir
            )
            var updatedManifest = rebuiltManifest(manifest, sources: preparedSources)

            // If a large photo set still slightly exceeds the cap, do one tighter image pass
            // down to exact RefPack dimensions at quality 0.85 before refusing.
            if try estimatedRequestBytes(files: preparedFiles, manifest: updatedManifest) > maxRequestBytes,
               preparedSources.contains(where: { $0.kind == .image }) {
                (preparedFiles, preparedSources) = try await compactImages(
                    originals: files,
                    currentFiles: preparedFiles,
                    currentSources: preparedSources,
                    manifest: manifest,
                    workingDirectory: ensureWorkingDir
                )
                updatedManifest = rebuiltManifest(manifest, sources: preparedSources)
            }

            return PreparedPayload(
                files: preparedFiles,
                manifest: updatedManifest,
                workingDirectory: createdDir ? workingDir : nil
            )
        } catch {
            if createdDir { try? FileManager.default.removeItem(at: workingDir) }
            throw error
        }
    }

    private static func prepareAllSources(
        files: [StagedReferenceInput],
        manifest: ReferenceAssetManifest,
        maxRequestBytes: Int,
        workingDirectory: () throws -> URL
    ) async throws -> ([StagedReferenceInput], [ReferenceAssetManifestSource]) {
        var preparedFiles: [StagedReferenceInput] = []
        var preparedSources: [ReferenceAssetManifestSource] = []
        let videoCount = max(1, manifest.sources.count(where: { $0.kind == .video }))
        let perVideoRawBudget = max(
            512 * 1024,
            Int(Double(maxRequestBytes) * 0.72 * 0.75) / videoCount
        )

        for (file, source) in zip(files, manifest.sources) {
            try Task.checkCancellation()
            let prepared: StagedReferenceInput = switch source.kind {
            case .image:
                try await prepareImage(
                    file,
                    megapixels: manifest.referenceMegapixels,
                    oversample: pictureOversampleFactor,
                    jpegQuality: defaultJPEGQuality,
                    workingDirectory: workingDirectory
                )
            case .video:
                try await prepareVideo(
                    file,
                    megapixels: manifest.referenceMegapixels,
                    framePolicy: manifest.videoFramePolicy,
                    targetRawBytes: perVideoRawBudget,
                    workingDirectory: workingDirectory
                )
            case .audio:
                try await prepareAudio(file, workingDirectory: workingDirectory)
            }
            preparedFiles.append(prepared)
            preparedSources.append(ReferenceAssetManifestSource(
                filename: prepared.stagedName,
                kind: source.kind,
                maskFilename: source.maskFilename,
                originalName: source.originalName
            ))
        }
        return (preparedFiles, preparedSources)
    }

    private static func compactImages(
        originals: [StagedReferenceInput],
        currentFiles: [StagedReferenceInput],
        currentSources: [ReferenceAssetManifestSource],
        manifest: ReferenceAssetManifest,
        workingDirectory: () throws -> URL
    ) async throws -> ([StagedReferenceInput], [ReferenceAssetManifestSource]) {
        var compactedFiles: [StagedReferenceInput] = []
        var compactedSources: [ReferenceAssetManifestSource] = []
        for (index, (file, source)) in zip(originals, manifest.sources).enumerated() {
            try Task.checkCancellation()
            if source.kind == .image {
                let compact = try await prepareImage(
                    file,
                    megapixels: manifest.referenceMegapixels,
                    oversample: 1.0,
                    jpegQuality: compactJPEGQuality,
                    forceEncode: true,
                    workingDirectory: workingDirectory
                )
                compactedFiles.append(compact)
                compactedSources.append(ReferenceAssetManifestSource(
                    filename: compact.stagedName,
                    kind: source.kind,
                    maskFilename: source.maskFilename,
                    originalName: source.originalName
                ))
            } else {
                compactedFiles.append(currentFiles[index])
                compactedSources.append(currentSources[index])
            }
        }
        return (compactedFiles, compactedSources)
    }

    static func estimatedRequestBytes(
        files: [StagedReferenceInput],
        manifest: ReferenceAssetManifest
    ) throws -> Int {
        let manifestBytes = try JSONEncoder().encode(manifest).count
        var total = manifestBytes
        for file in files {
            let size = try file.source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            total += (size + 2) / 3 * 4
        }
        return total
    }

    static func replacingExtension(_ stagedName: String, with newExtension: String) -> String {
        let stem = URL(fileURLWithPath: stagedName).deletingPathExtension().lastPathComponent
        return "\(stem).\(newExtension)"
    }

    private static func rebuiltManifest(
        _ manifest: ReferenceAssetManifest,
        sources: [ReferenceAssetManifestSource]
    ) -> ReferenceAssetManifest {
        ReferenceAssetManifest(
            slug: manifest.slug,
            name: manifest.name,
            trigger: manifest.trigger,
            role: manifest.role,
            conceptType: manifest.conceptType,
            description: manifest.description,
            formats: manifest.formats,
            referenceMegapixels: manifest.referenceMegapixels,
            videoFramePolicy: manifest.videoFramePolicy,
            sources: sources
        )
    }

    // MARK: - Pictures

    private static func prepareImage(
        _ file: StagedReferenceInput,
        megapixels: Double,
        oversample: Double,
        jpegQuality: Double,
        forceEncode: Bool = false,
        workingDirectory: () throws -> URL
    ) async throws -> StagedReferenceInput {
        let ext = file.source.pathExtension.lowercased()
        let rawSize = try file.source.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let metadata = try readImageMetadata(url: file.source)
        let target = targetImageDimensions(
            width: metadata.orientedWidth,
            height: metadata.orientedHeight,
            megapixels: megapixels,
            oversample: oversample
        )
        let needsFormatConversion = !workerImageExtensions.contains(ext)
        let needsOrientationBake = metadata.orientation != 1
        let needsResize = metadata.orientedWidth > target.width || metadata.orientedHeight > target.height
        let needsShrinkBytes = rawSize > passthroughImageMaxBytes
        if !forceEncode, !needsFormatConversion, !needsOrientationBake, !needsResize, !needsShrinkBytes {
            return file
        }

        let workDir = try workingDirectory()
        let stagedName = replacingExtension(file.stagedName, with: "jpg")
        let destination = workDir.appendingPathComponent(stagedName)
        let sourceURL = file.source
        try await Task.detached(priority: .userInitiated) {
            try encodePreparedJPEG(
                from: sourceURL,
                to: destination,
                width: target.width,
                height: target.height,
                quality: jpegQuality
            )
        }.value

        if !needsFormatConversion, !needsOrientationBake, !needsResize {
            let newSize = (try? destination.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? Int.max
            if newSize >= rawSize {
                try? FileManager.default.removeItem(at: destination)
                return file
            }
        }
        return StagedReferenceInput(
            source: destination,
            stagedName: stagedName,
            sampleID: file.sampleID,
            isAudio: false
        )
    }

    private struct ImageMetadata {
        let orientedWidth: Int
        let orientedHeight: Int
        let orientation: Int
    }

    private static func readImageMetadata(url: URL) throws -> ImageMetadata {
        let accessed = url.startAccessingSecurityScopedResource()
        defer { if accessed { url.stopAccessingSecurityScopedResource() } }
        guard let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            throw StudioError.message("Could not read image dimensions for ‘\(url.lastPathComponent)’.")
        }
        let orientation = (props[kCGImagePropertyOrientation] as? Int) ?? 1
        let rotated = (5 ... 8).contains(orientation)
        return ImageMetadata(
            orientedWidth: rotated ? height : width,
            orientedHeight: rotated ? width : height,
            orientation: orientation
        )
    }

    private static func decodeOrientedForResize(from sourceURL: URL, maxTargetEdge: Int) throws -> CGImage {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else {
            return try MediaEditor.orientedImage(Data(contentsOf: sourceURL))
        }
        let maxEdge = min(max(width, height), max(maxTargetEdge * 2, 1))
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxEdge,
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw StudioError.message("Could not decode ‘\(sourceURL.lastPathComponent)’.")
        }
        return image
    }

    private static func encodePreparedJPEG(
        from sourceURL: URL,
        to destinationURL: URL,
        width: Int,
        height: Int,
        quality: Double
    ) throws {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }
        let oriented = try decodeOrientedForResize(from: sourceURL, maxTargetEdge: max(width, height))
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else {
            throw StudioError.message(
                "Could not allocate image buffer while preparing ‘\(sourceURL.lastPathComponent)’."
            )
        }
        context.interpolationQuality = .high
        // Fill pure white first so cutouts or any transparent edges stay cleanly on white.
        context.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.draw(oriented, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let rendered = context.makeImage() else {
            throw StudioError.message("Could not render resized image for ‘\(sourceURL.lastPathComponent)’.")
        }
        let data = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            data, UTType.jpeg.identifier as CFString, 1, nil
        ) else {
            throw StudioError.message("Could not encode JPEG for ‘\(sourceURL.lastPathComponent)’.")
        }
        let options = [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary
        CGImageDestinationAddImage(destination, rendered, options)
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("Could not write JPEG for ‘\(sourceURL.lastPathComponent)’.")
        }
        try (data as Data).write(to: destinationURL, options: .atomic)
    }
}
