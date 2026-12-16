import AVFoundation

/// Sound converted to the export rate before it is mixed.
///
/// `AVAssetReader` can lose 32 samples when it changes a track's rate: a short gap, then everything late by 0.7 ms.
/// Reading at the track's own rate is exact, so the rate is changed here instead.
enum SceneSound {
    struct Source {
        let track: AVAssetTrack
        /// Where the track's first sample sits in the movie it came from. Nil while this is still that movie's track.
        let movedFrom: CMTime?
        /// A track stops loading once its asset is released.
        let asset: AVAsset
    }

    /// The track itself when it is already at the export rate, or a converted copy in `folder`.
    static func prepare(_ track: AVAssetTrack, of asset: AVAsset, in folder: URL) async throws -> Source {
        let (formats, range) = try await track.load(.formatDescriptions, .timeRange)
        let rates = formats.compactMap { $0.audioStreamBasicDescription?.mSampleRate }
        guard let rate = rates.first, rate > 0, rates.contains(where: { $0 != Double(ScenePCM.rate) }) else {
            return Source(track: track, movedFrom: nil, asset: asset)
        }
        let channels = min(2, formats.compactMap { $0.audioStreamBasicDescription?.mChannelsPerFrame }.max() ?? 2)
        let file = folder.appendingPathComponent(UUID().uuidString + ".caf")
        try convert(track, of: asset, range: range, rate: rate, channels: channels, to: file)
        let copy = AVURLAsset(url: file, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        guard let converted = try await copy.loadTracks(withMediaType: .audio).first else { throw unreadable }
        return Source(track: converted, movedFrom: range.start, asset: copy)
    }

    private static let unreadable = ShotsMediaError("A shot’s sound could not be prepared for export.")

    private static func convert(
        _ track: AVAssetTrack, of asset: AVAsset, range: CMTimeRange, rate: Double, channels: UInt32, to file: URL
    ) throws {
        guard let from = AVAudioFormat(
                  commonFormat: .pcmFormatFloat32, sampleRate: rate, channels: channels, interleaved: true
              ), let into = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: Double(ScenePCM.rate), channels: channels, interleaved: true
        ), let converter = AVAudioConverter(from: from, to: into),
              let output = AVAudioPCMBuffer(pcmFormat: into, frameCapacity: 16384) else { throw unreadable }
        converter.sampleRateConverterQuality = AVAudioQuality.max.rawValue
        let reading = try NativeSound(track, of: asset, start: range.start, format: from)
        let writer = try AVAudioFile(
            forWriting: file, settings: into.settings, commonFormat: .pcmFormatFloat32, interleaved: true
        )
        let wanted = AVAudioFramePosition((range.duration.seconds * Double(ScenePCM.rate)).rounded())
        var status = AVAudioConverterOutputStatus.haveData
        while status == .haveData, writer.length < wanted {
            try Task.checkCancellation()
            var failure: NSError?
            status = converter.convert(to: output, error: &failure) { _, state in
                let next = reading.next()
                state.pointee = next == nil ? .endOfStream : .haveData
                return next
            }
            if let error = reading.failure ?? failure { throw error }
            output.frameLength = AVAudioFrameCount(min(
                AVAudioFramePosition(output.frameLength), wanted - writer.length
            ))
            if output.frameLength > 0 { try writer.write(from: output) }
        }
        guard writer.length > 0 else { throw unreadable }
    }
}

/// A track's own samples in order, with silence where the movie has none. Read only inside one conversion.
private final class NativeSound: @unchecked Sendable {
    private(set) var failure: (any Error)?
    private let reader: AVAssetReader
    private let output: AVAssetReaderTrackOutput
    private let start: CMTime
    private let format: AVAudioFormat
    private var position: AVAudioFramePosition = 0
    private var waiting: AVAudioPCMBuffer?

    init(_ track: AVAssetTrack, of asset: AVAsset, start: CMTime, format: AVAudioFormat) throws {
        self.start = start
        self.format = format
        reader = try AVAssetReader(asset: asset)
        output = AVAssetReaderTrackOutput(track: track, outputSettings: format.settings)
        guard reader.canAdd(output) else { throw ShotsMediaError("A shot’s sound could not be read.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ShotsMediaError("A shot’s sound could not be read.") }
    }

    func next() -> AVAudioPCMBuffer? {
        if let waiting {
            self.waiting = nil
            position += AVAudioFramePosition(waiting.frameLength)
            return waiting
        }
        do {
            while let sample = output.copyNextSampleBuffer() {
                let count = sample.numSamples
                guard count > 0 else { continue }
                let offset = (sample.presentationTimeStamp - start).seconds * format.sampleRate
                let buffer = try samples(sample, count: count)
                let gap = AVAudioFramePosition(offset.rounded()) - position
                guard gap > 1 else {
                    position += AVAudioFramePosition(count)
                    return buffer
                }
                waiting = buffer
                position += gap
                return try silence(gap)
            }
            if reader.status == .failed { throw reader.error ?? ShotsMediaError("A shot’s sound could not be read.") }
        } catch { failure = error }
        return nil
    }

    private func samples(_ sample: CMSampleBuffer, count: Int) throws -> AVAudioPCMBuffer {
        let buffer = try buffer(count)
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(
            sample, at: 0, frameCount: Int32(count), into: buffer.mutableAudioBufferList
        )
        guard status == noErr else { throw ShotsMediaError("A shot’s sound could not be read.") }
        return buffer
    }

    private func silence(_ count: AVAudioFramePosition) throws -> AVAudioPCMBuffer {
        let buffer = try buffer(Int(count))
        for part in UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList) {
            if let data = part.mData { memset(data, 0, Int(part.mDataByteSize)) }
        }
        return buffer
    }

    private func buffer(_ count: Int) throws -> AVAudioPCMBuffer {
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else {
            throw ShotsMediaError("A shot’s sound is too long to prepare.")
        }
        buffer.frameLength = AVAudioFrameCount(count)
        return buffer
    }
}
