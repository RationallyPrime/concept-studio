@preconcurrency import AVFoundation
import CoreGraphics
import CoreVideo
import Foundation
import ShotsMedia
import Synchronization

extension ServerlessReferenceMediaPrep {
    // MARK: - Video Clips

    static func prepareVideo(
        _ file: StagedReferenceInput,
        megapixels: Double,
        framePolicy: RefPackVideoFramePolicy,
        targetRawBytes: Int,
        workingDirectory: () throws -> URL
    ) async throws -> StagedReferenceInput {
        let sourceURL = file.source
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let info = try await MediaEditor.videoInfo(url: sourceURL)
        let targetSize = targetVideoDimensions(
            width: info.width, height: info.height, megapixels: megapixels
        )
        let timeline = await (try? MediaEditor.videoTimeline(url: sourceURL))
        let (sourceFrameCount, effectiveFPS) = resolvedVideoTiming(info: info, timeline: timeline)
        let targetFrames = ReferenceTokenCalculator.alignRefPackVideoFrames(
            frameCount: sourceFrameCount, fps: effectiveFPS, policy: framePolicy
        )
        let rawSize = try sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let ext = sourceURL.pathExtension.lowercased()
        let alreadyOptimal = ext == "mp4"
            && rawSize <= passthroughVideoMaxBytes
            && info.width == targetSize.width
            && info.height == targetSize.height
            && abs(effectiveFPS - ReferenceTokenCalculator.videoFPS) < 0.05
            && sourceFrameCount == targetFrames
            && !info.hasAudio
        if alreadyOptimal {
            return file
        }

        let workDir = try workingDirectory()
        let stagedName = replacingExtension(file.stagedName, with: "mp4")
        let destination = workDir.appendingPathComponent(stagedName)
        let bitrate = targetVideoBitrate(
            width: targetSize.width,
            height: targetSize.height,
            targetFrames: targetFrames,
            targetRawBytes: targetRawBytes
        )

        try await transcodeVideoToRefPackSpec(
            from: sourceURL,
            to: destination,
            width: targetSize.width,
            height: targetSize.height,
            targetFrames: targetFrames,
            bitrate: bitrate
        )

        return StagedReferenceInput(
            source: destination,
            stagedName: stagedName,
            sampleID: file.sampleID,
            isAudio: false
        )
    }

    private static func resolvedVideoTiming(
        info: VideoInfo,
        timeline: VideoTimeline?
    ) -> (frames: Int, fps: Double) {
        if let timeline, timeline.times.count >= 2, timeline.end.seconds > 0 {
            return (timeline.times.count, Double(timeline.times.count) / timeline.end.seconds)
        }
        let safeFPS = info.fps > 0 ? info.fps : ReferenceTokenCalculator.videoFPS
        return (max(2, Int((info.duration * safeFPS).rounded())), safeFPS)
    }

    private static func targetVideoBitrate(
        width: Int,
        height: Int,
        targetFrames: Int,
        targetRawBytes: Int
    ) -> Int {
        let targetDuration = Double(targetFrames) / ReferenceTokenCalculator.videoFPS
        let naturalBitrate = min(
            maximumVideoBitrate,
            max(1_200_000, Int(Double(width * height) * 4.0))
        )
        let budgetBitrate = targetDuration > 0
            ? Int(Double(targetRawBytes) * 8.0 * 0.85 / targetDuration)
            : naturalBitrate
        return max(minimumVideoBitrate, min(naturalBitrate, budgetBitrate))
    }

    private static func transcodeVideoToRefPackSpec(
        from sourceURL: URL,
        to destinationURL: URL,
        width: Int,
        height: Int,
        targetFrames: Int,
        bitrate: Int
    ) async throws {
        let asset = AVURLAsset(url: sourceURL)
        guard let track = try await asset.loadTracks(withMediaType: .video).first else {
            throw StudioError.message("‘\(sourceURL.lastPathComponent)’ has no readable video track.")
        }
        let composition = try await makeRefPackVideoComposition(
            asset: asset, track: track, width: width, height: height, name: sourceURL.lastPathComponent
        )
        let spec = VideoTranscodeSpec(
            width: width, height: height, targetFrames: targetFrames, bitrate: bitrate
        )
        let cancelled = Mutex(false)
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                mediaQueue.async {
                    continuation.resume(with: Result {
                        try runVideoTranscode(
                            asset: asset,
                            track: track,
                            composition: composition,
                            to: destinationURL,
                            spec: spec,
                            checkCancellation: {
                                if cancelled.withLock({ $0 }) { throw CancellationError() }
                            }
                        )
                    })
                }
            }
        } onCancel: {
            cancelled.withLock { $0 = true }
        }
        try Task.checkCancellation()
    }

    private static func makeRefPackVideoComposition(
        asset: AVURLAsset,
        track: AVAssetTrack,
        width: Int,
        height: Int,
        name: String
    ) async throws -> AVMutableVideoComposition {
        let naturalSize = try await track.load(.naturalSize)
        let preferredTransform = try await track.load(.preferredTransform)
        let duration = try await asset.load(.duration)
        let trackEnd = try await track.load(.timeRange).end
        let oriented = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform)
        guard oriented.width > 0, oriented.height > 0 else {
            throw StudioError.message("‘\(name)’ has invalid video dimensions.")
        }
        let transform = preferredTransform
            .concatenating(CGAffineTransform(translationX: -oriented.minX, y: -oriented.minY))
            .concatenating(CGAffineTransform(
                scaleX: CGFloat(width) / oriented.width,
                y: CGFloat(height) / oriented.height
            ))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: track)
        layer.setTransform(transform, at: .zero)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: max(duration, trackEnd))
        instruction.layerInstructions = [layer]

        let composition = AVMutableVideoComposition()
        composition.renderSize = CGSize(width: width, height: height)
        composition.frameDuration = CMTime(value: 1, timescale: Int32(ReferenceTokenCalculator.videoFPS))
        composition.instructions = [instruction]
        return composition
    }

    private struct VideoTranscodeSpec {
        let width: Int
        let height: Int
        let targetFrames: Int
        let bitrate: Int
    }

    private static func runVideoTranscode(
        asset: AVURLAsset,
        track: AVAssetTrack,
        composition: AVMutableVideoComposition,
        to destinationURL: URL,
        spec: VideoTranscodeSpec,
        checkCancellation: () throws -> Void
    ) throws {
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderVideoCompositionOutput(
            videoTracks: [track],
            videoSettings: [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        )
        output.videoComposition = composition
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else {
            throw StudioError.message("Could not read video frames for serverless preparation.")
        }
        reader.add(output)

        let (writer, input, adaptor) = try makeVideoWriter(to: destinationURL, spec: spec)
        guard reader.startReading(), writer.startWriting() else {
            throw reader.error ?? writer.error ?? StudioError.message("Could not start video preparation.")
        }
        writer.startSession(atSourceTime: .zero)

        do {
            try streamVideoFrames(
                from: reader, output: output, into: writer, input: input, adaptor: adaptor,
                targetFrames: spec.targetFrames, checkCancellation: checkCancellation
            )
        } catch {
            reader.cancelReading()
            writer.cancelWriting()
            throw error
        }
        input.markAsFinished()
        writer.endSession(
            atSourceTime: CMTime(value: Int64(spec.targetFrames), timescale: Int32(ReferenceTokenCalculator.videoFPS))
        )
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        try checkCancellation()
        if writer.status != .completed {
            throw writer.error ?? StudioError.message("Video preparation did not finish cleanly.")
        }
    }

    private static func makeVideoWriter(
        to destinationURL: URL,
        spec: VideoTranscodeSpec
    ) throws -> (AVAssetWriter, AVAssetWriterInput, AVAssetWriterInputPixelBufferAdaptor) {
        let writer = try AVAssetWriter(outputURL: destinationURL, fileType: .mp4)
        let fps = Int(ReferenceTokenCalculator.videoFPS)
        let compression: [String: Any] = [
            AVVideoAverageBitRateKey: spec.bitrate,
            AVVideoExpectedSourceFrameRateKey: fps,
            AVVideoMaxKeyFrameIntervalKey: fps,
            AVVideoProfileLevelKey: AVVideoProfileLevelH264HighAutoLevel,
        ]
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: spec.width,
                AVVideoHeightKey: spec.height,
                AVVideoCompressionPropertiesKey: compression,
            ]
        )
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: spec.width,
                kCVPixelBufferHeightKey as String: spec.height,
            ]
        )
        guard writer.canAdd(input) else {
            throw StudioError.message("Could not create H.264 encoder for serverless video preparation.")
        }
        writer.add(input)
        return (writer, input, adaptor)
    }

    private static func streamVideoFrames(
        from reader: AVAssetReader,
        output: AVAssetReaderVideoCompositionOutput,
        into writer: AVAssetWriter,
        input: AVAssetWriterInput,
        adaptor: AVAssetWriterInputPixelBufferAdaptor,
        targetFrames: Int,
        checkCancellation: () throws -> Void
    ) throws {
        let timescale = Int32(ReferenceTokenCalculator.videoFPS)
        var emitted = 0
        var lastSample: CMSampleBuffer?
        var lastPixelBuffer: CVPixelBuffer?

        while emitted < targetFrames, let sample = output.copyNextSampleBuffer() {
            try checkCancellation()
            guard let pixelBuffer = CMSampleBufferGetImageBuffer(sample) else { continue }
            try waitForVideoWriterInput(input, writer: writer, checkCancellation: checkCancellation)
            let pts = CMTime(value: Int64(emitted), timescale: timescale)
            guard adaptor.append(pixelBuffer, withPresentationTime: pts) else {
                throw writer.error ?? StudioError.message("Failed while encoding prepared video clip.")
            }
            lastSample = sample
            lastPixelBuffer = pixelBuffer
            emitted += 1
        }
        if reader.status == .failed {
            throw reader.error ?? StudioError.message("Video decoding failed during serverless preparation.")
        }
        if reader.status == .reading {
            reader.cancelReading()
        }
        guard lastSample != nil, let finalFrame = lastPixelBuffer, emitted > 0 else {
            throw reader.error ?? StudioError.message("No video frames could be decoded for serverless preparation.")
        }
        while emitted < targetFrames {
            try waitForVideoWriterInput(input, writer: writer, checkCancellation: checkCancellation)
            let pts = CMTime(value: Int64(emitted), timescale: timescale)
            guard adaptor.append(finalFrame, withPresentationTime: pts) else {
                throw writer.error ?? StudioError.message("Failed while padding prepared video clip.")
            }
            emitted += 1
        }
    }

    private static func waitForVideoWriterInput(
        _ input: AVAssetWriterInput,
        writer: AVAssetWriter,
        checkCancellation: () throws -> Void
    ) throws {
        while !input.isReadyForMoreMediaData {
            try checkCancellation()
            guard writer.status == .writing else {
                throw writer.error ?? StudioError.message("Video encoder stopped unexpectedly during preparation.")
            }
            Thread.sleep(forTimeInterval: 0.002)
        }
        guard writer.status == .writing else {
            throw writer.error ?? StudioError.message("Video encoder stopped unexpectedly during preparation.")
        }
    }

    // MARK: - Audio Clips

    static func prepareAudio(
        _ file: StagedReferenceInput,
        workingDirectory: () throws -> URL
    ) async throws -> StagedReferenceInput {
        let sourceURL = file.source
        let rawSize = try sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let ext = sourceURL.pathExtension.lowercased()
        let workerAudio = ReferenceAssetPaths.supportedAudioExtensions.contains(ext)
        if workerAudio, rawSize <= passthroughAudioMaxBytes {
            return file
        }

        let workDir = try workingDirectory()
        let targetSampleRate = Double(H3ReferenceBudget.shared.audioSampleRate)
        let (destination, stagedName) = try await Task.detached(priority: .userInitiated) {
            try resampleAudioForServerless(
                from: sourceURL,
                stagedName: file.stagedName,
                in: workDir,
                targetSampleRate: targetSampleRate
            )
        }.value

        if workerAudio {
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
            isAudio: true
        )
    }

    private static func resampleAudioForServerless(
        from sourceURL: URL,
        stagedName: String,
        in workDir: URL,
        targetSampleRate: Double
    ) throws -> (URL, String) {
        let accessed = sourceURL.startAccessingSecurityScopedResource()
        defer { if accessed { sourceURL.stopAccessingSecurityScopedResource() } }

        let inputFile = try AVAudioFile(forReading: sourceURL)
        let inputFormat = inputFile.processingFormat
        let sourceRate = inputFormat.sampleRate
        guard sourceRate > 0, inputFile.length > 0 else {
            throw StudioError.message("Audio file ‘\(sourceURL.lastPathComponent)’ is empty or unreadable.")
        }
        let channels = AVAudioChannelCount(min(2, max(1, Int(inputFormat.channelCount))))
        let durationSeconds = Double(inputFile.length) / sourceRate
        let estimatedWAVBytes = Int((durationSeconds * targetSampleRate * Double(channels) * 2).rounded()) + 44
        let useAAC = estimatedWAVBytes > losslessAudioMaxBytes

        let outExt = useAAC ? "m4a" : "wav"
        let outStagedName = replacingExtension(stagedName, with: outExt)
        let destination = workDir.appendingPathComponent(outStagedName)
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: targetSampleRate,
            channels: channels,
            interleaved: false
        ), let converter = AVAudioConverter(from: inputFormat, to: targetFormat) else {
            throw StudioError.message("Could not prepare audio converter for ‘\(sourceURL.lastPathComponent)’.")
        }
        let outputFile = try AVAudioFile(
            forWriting: destination,
            settings: audioOutputSettings(useAAC: useAAC, sampleRate: targetSampleRate, channels: channels),
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try convertAudio(
            from: inputFile, to: outputFile, using: converter,
            inputFormat: inputFormat, targetFormat: targetFormat, name: sourceURL.lastPathComponent
        )
        return (destination, outStagedName)
    }

    private static func audioOutputSettings(
        useAAC: Bool,
        sampleRate: Double,
        channels: AVAudioChannelCount
    ) -> [String: Any] {
        if useAAC {
            return [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: Int(channels),
                AVEncoderBitRateKey: channels == 1 ? 128_000 : 192_000,
            ]
        }
        return [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: Int(channels),
            AVLinearPCMBitDepthKey: 16,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    private static func convertAudio(
        from inputFile: AVAudioFile,
        to outputFile: AVAudioFile,
        using converter: AVAudioConverter,
        inputFormat: AVAudioFormat,
        targetFormat: AVAudioFormat,
        name: String
    ) throws {
        let chunkFrames: AVAudioFrameCount = 8192
        guard let inputBuffer = AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: chunkFrames),
              let outputBuffer = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: chunkFrames) else {
            throw StudioError.message("Could not allocate audio buffers for ‘\(name)’.")
        }
        var reachedEOF = false
        var readFailure: Error?
        while true {
            outputBuffer.frameLength = 0
            var conversionError: NSError?
            let status = converter.convert(to: outputBuffer, error: &conversionError) { _, outStatus in
                if reachedEOF || inputFile.framePosition >= inputFile.length {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                inputBuffer.frameLength = 0
                do {
                    try inputFile.read(into: inputBuffer, frameCount: chunkFrames)
                } catch {
                    readFailure = error
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inputBuffer.frameLength == 0 {
                    reachedEOF = true
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inputBuffer
            }
            if let readFailure { throw readFailure }
            if let conversionError { throw conversionError }
            if outputBuffer.frameLength > 0 {
                try outputFile.write(from: outputBuffer)
            }
            if status == .endOfStream || status == .error { break }
        }
    }
}
