import AVFoundation

extension SceneMovie {
    /// Writes to a new file in the destination staging area. The caller publishes the completed export.
    static func write(
        _ cut: SceneCut,
        codec: SceneCodec,
        gainDB: Double,
        to url: URL,
        didWriteFrame: (@Sendable (CMTime) -> Void)? = nil
    ) async throws {
        try await withTaskExecutorPreference(SceneReadExecutor.shared) {
            try await encode(cut, codec: codec, gainDB: gainDB, to: url, didWriteFrame: didWriteFrame)
        }
    }

    private static func encode(
        _ cut: SceneCut, codec: SceneCodec, gainDB: Double, to url: URL, didWriteFrame: (@Sendable (CMTime) -> Void)?
    ) async throws {
        let soundFolder = FileManager.default.temporaryDirectory.appendingPathComponent("sound-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: soundFolder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: soundFolder) }
        let timeline = try await timeline(cut, soundFolder: soundFolder)
        let reader = try AVAssetReader(asset: timeline.asset)
        let writer = try AVAssetWriter(url: url, fileType: codec == .proRes ? .mov : .mp4)
        let video = try await timeline.asset.loadTracks(withMediaType: .video)
        let pictures = AVAssetReaderVideoCompositionOutput(videoTracks: video, videoSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
        ])
        pictures.videoComposition = timeline.picture
        var videoSettings: [String: Any] = [
            AVVideoCodecKey: codec == .proRes ? AVVideoCodecType.proRes422 : AVVideoCodecType.h264,
            AVVideoWidthKey: cut.size.width, AVVideoHeightKey: cut.size.height,
        ]
        if codec == .h264 {
            videoSettings[AVVideoCompressionPropertiesKey] = [AVVideoAllowFrameReorderingKey: false]
        }
        var streams = try [Stream(
            reader: reader,
            output: pictures,
            writer: writer,
            type: .video,
            settings: videoSettings,
            format: codec.rawValue
        )]
        let audio = try await timeline.asset.loadTracks(withMediaType: .audio)
        if !audio.isEmpty {
            let mix = AVAssetReaderAudioMixOutput(audioTracks: audio, audioSettings: ScenePCM.readSettings)
            var settings: [String: Any] = [AVSampleRateKey: Double(ScenePCM.rate), AVNumberOfChannelsKey: 2]
            if codec == .proRes {
                settings[AVFormatIDKey] = kAudioFormatLinearPCM
                settings[AVLinearPCMBitDepthKey] = 24
                settings[AVLinearPCMIsBigEndianKey] = false
                settings[AVLinearPCMIsFloatKey] = false
                settings[AVLinearPCMIsNonInterleaved] = false
            } else {
                settings[AVFormatIDKey] = kAudioFormatMPEG4AAC
                settings[AVEncoderBitRateKey] = 256_000
            }
            try streams.append(Stream(
                reader: reader,
                output: mix,
                writer: writer,
                type: .audio,
                settings: settings,
                format: codec == .h264 ? "AAC stereo for H.264" : "24-bit PCM stereo for ProRes",
                levels: SceneLevels(cut, gainDB: gainDB)
            ))
        }
        writer.movieTimeScale = clockScale
        guard writer.startWriting() else { throw writer.error ?? ShotsMediaError("Cannot encode \(codec.rawValue).") }
        do {
            writer.startSession(atSourceTime: .zero)
            guard reader.startReading() else { throw reader.error ?? ShotsMediaError("Cannot read the scene.") }
            try await transfer(&streams, reader: reader, writer: writer, didWriteFrame: didWriteFrame)
            writer.endSession(atSourceTime: cut.duration)
            await writer.finishWriting()
            guard writer.status == .completed else { throw writer.error ?? ShotsMediaError("Movie writing failed.") }
            try Task.checkCancellation()
        } catch {
            reader.cancelReading()
            if writer.status == .writing { writer.cancelWriting() }
            try? FileManager.default.removeItem(at: url)
            throw error
        }
    }

    private static func transfer(
        _ streams: inout [Stream], reader: AVAssetReader, writer: AVAssetWriter,
        didWriteFrame: (@Sendable (CMTime) -> Void)?
    ) async throws {
        while !streams.isEmpty {
            try Task.checkCancellation()
            guard writer.status == .writing else { throw writer.error ?? ShotsMediaError("Movie writing stopped.") }
            var progressed = false
            for index in streams.indices.reversed() where streams[index].input.isReadyForMoreMediaData {
                let stream = streams[index]
                if let sample = stream.output.copyNextSampleBuffer() {
                    try stream.append(sample, writer: writer)
                    if stream.input.mediaType == .video { didWriteFrame?(sample.presentationTimeStamp) }
                } else {
                    if let error = reader.error { throw error }
                    stream.input.markAsFinished()
                    streams.remove(at: index)
                }
                progressed = true
            }
            if !progressed { try await Task.sleep(for: .milliseconds(2)) }
        }
        guard reader.status == .completed else { throw reader.error ?? ShotsMediaError("Scene reading stopped.") }
    }

    private struct Stream {
        let input: AVAssetWriterInput
        let output: AVAssetReaderOutput
        let levels: SceneLevels?

        init(
            reader: AVAssetReader,
            output: AVAssetReaderOutput,
            writer: AVAssetWriter,
            type: AVMediaType,
            settings: [String: Any],
            format: String,
            levels: SceneLevels? = nil
        ) throws {
            self.output = output
            self.levels = levels
            guard reader.canAdd(output) else {
                throw ShotsMediaError(
                    "Cannot read the scene’s \(type == .video ? "video" : "audio mix") for \(format)."
                )
            }
            guard writer.canApply(outputSettings: settings, forMediaType: type) else {
                throw ShotsMediaError("The \(format) encoder is unavailable with the selected settings.")
            }
            input = AVAssetWriterInput(mediaType: type, outputSettings: settings)
            if type == .video { input.mediaTimeScale = SceneMovie.clockScale }
            guard writer.canAdd(input) else { throw ShotsMediaError("Cannot add the \(format) track to this movie.") }
            reader.add(output)
            writer.add(input)
        }

        func append(_ sample: CMSampleBuffer, writer: AVAssetWriter) throws {
            if let levels, !levels.isUnity { try SceneMovie.scalePCM(sample, by: levels) }
            guard input.append(sample) else { throw writer.error ?? ShotsMediaError("Couldn't append movie data.") }
        }
    }

    static func scalePCM(_ sample: CMSampleBuffer, by levels: SceneLevels) throws {
        // alwaysCopiesSampleData is true. Scale the private decoded buffer, never the source file.
        guard let buffer = CMSampleBufferGetDataBuffer(sample) else {
            throw ShotsMediaError("Cannot read the scene's PCM samples.")
        }
        var scaled = try ScenePCM.samples(sample)
        guard !scaled.isEmpty else { return }
        let start = sample.outputPresentationTimeStamp.convertScale(ScenePCM.rate, method: .roundHalfAwayFromZero).value
        levels.scale(&scaled, from: start)
        let result = scaled.withUnsafeBytes { bytes in
            CMBlockBufferReplaceDataBytes(
                with: bytes.baseAddress!,
                blockBuffer: buffer,
                offsetIntoDestination: 0,
                dataLength: bytes.count
            )
        }
        guard result == noErr else { throw ShotsMediaError("Cannot apply the scene's audio gain.") }
    }
}
