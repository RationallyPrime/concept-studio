import AVFoundation
import Foundation

public enum LoudnessTarget: String, CaseIterable, Codable, Sendable {
    case noChange = "No change"
    case minus16 = "−16 LUFS"
    case streaming = "Streaming (−14 LUFS)"
    case broadcast = "Broadcast (−23 LUFS)"

    var lufs: Double? {
        switch self {
        case .noChange: nil
        case .minus16: -16
        case .streaming: -14
        case .broadcast: -23
        }
    }
}

/// Measurements at the stereo PCM mix bus. Peaks are sample peaks in dBFS.
public struct SceneLoudness: Sendable {
    public let beforeLUFS: Double?
    public let afterLUFS: Double?
    public let beforePeakDB: Double?
    public let afterPeakDB: Double?
    public let gainDB: Double

    public static func measure(_ cut: SceneCut, target: LoudnessTarget) async throws -> Self {
        let composition = try await SceneMovie.composition(cut)
        return try await measure(composition, target: target, levels: SceneLevels(cut))
    }

    public static func measure(url: URL, target: LoudnessTarget = .minus16) async throws -> Self {
        try await measure(AVURLAsset(url: url), target: target)
    }

    static func measure(
        _ asset: AVAsset, target: LoudnessTarget, levels: SceneLevels? = nil
    ) async throws -> Self {
        try await withTaskExecutorPreference(SceneReadExecutor.shared) {
            try Task.checkCancellation()
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            let duration = try await asset.load(.duration)
            return try read(asset: asset, tracks: tracks, duration: duration, target: target, levels: levels)
        }
    }

    private static func read(
        asset: AVAsset,
        tracks: [AVAssetTrack],
        duration: CMTime,
        target: LoudnessTarget,
        levels: SceneLevels?
    ) throws -> Self {
        var meter = ProgramLoudnessMeter()
        guard !tracks.isEmpty else { return meter.result(target: target) }
        try ScenePCM.read(asset, tracks: tracks, duration: duration, levels: levels) {
            try meter.addSilence(frames: $0)
        } sound: { samples in
            for index in stride(from: samples.startIndex, to: samples.endIndex, by: 2) {
                meter.add(left: Double(samples[index]), right: Double(samples[index + 1]))
            }
        }
        return meter.result(target: target)
    }
}

/// Both the encoder and meter consume the same stereo downmix and sample rate.
enum ScenePCM {
    static let rate: CMTimeScale = 48000
    static var readSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: Double(rate), AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false,
        ]
    }

    /// Reads the whole mix once, in order. `silence` gets a count of frames with no sound in them, and `sound` gets
    /// interleaved stereo samples. Together they last exactly as long as `duration`.
    static func read(
        _ asset: AVAsset, tracks: [AVAssetTrack], duration: CMTime, levels: SceneLevels?,
        silence: (Int64) throws -> Void, sound: (ArraySlice<Float>) -> Void
    ) throws {
        let end = duration.convertScale(rate, method: .roundHalfAwayFromZero).value
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderAudioMixOutput(audioTracks: tracks, audioSettings: readSettings)
        guard reader.canAdd(output) else { throw ShotsMediaError("Cannot decode the scene’s audio mix.") }
        reader.add(output)
        guard reader.startReading() else { throw reader.error ?? ShotsMediaError("Cannot read the scene’s audio.") }
        defer { if reader.status == .reading { reader.cancelReading() } }
        var position: Int64 = 0
        while let sample = output.copyNextSampleBuffer() {
            try Task.checkCancellation()
            let start = sample.presentationTimeStamp.convertScale(rate, method: .roundHalfAwayFromZero).value
            try silence(min(start, end) - position)
            position = max(position, min(start, end))
            var samples = try samples(sample)
            if let levels, !levels.isUnity { levels.scale(&samples, from: start) }
            let skip = Int(min(max(0, position - start), Int64(samples.count / 2))) * 2
            let length = min(Int(end - position) * 2, samples.count - skip)
            sound(samples[skip ..< skip + length])
            position += Int64(length / 2)
        }
        guard reader.status == .completed
        else { throw reader.error ?? ShotsMediaError("The audio read stopped early.") }
        try silence(end - position)
    }

    static func samples(_ sample: CMSampleBuffer) throws -> [Float] {
        guard let block = sample.dataBuffer else { throw ShotsMediaError("An audio buffer had no PCM samples.") }
        let count = block.dataLength
        guard count == sample.numSamples * 2 * MemoryLayout<Float>.size else {
            throw ShotsMediaError("The audio reader returned an unexpected stereo sample format.")
        }
        return try Array(unsafeUninitializedCapacity: count / MemoryLayout<Float>.size) { buffer, initialized in
            guard count > 0, let address = buffer.baseAddress else { return }
            guard CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: count, destination: address) == noErr
            else { throw ShotsMediaError("Could not read the scene’s PCM samples.") }
            initialized = buffer.count
        }
    }
}
