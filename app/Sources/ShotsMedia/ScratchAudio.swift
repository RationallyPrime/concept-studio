import AVFoundation
import PrevisCore

/// Reads a scratch recording once when it is imported. The peak samples follow source time, not playback time.
public enum ScratchAudio {
    public static func folder(beside document: URL) -> URL {
        document.deletingLastPathComponent().appendingPathComponent("shots-audio", isDirectory: true)
    }

    public static func waveform(at url: URL) async throws -> (duration: Double, peaks: [Double]) {
        try await Task.detached(priority: .userInitiated) {
            let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
            let format = file.processingFormat
            guard file.length > 0, format.sampleRate > 0,
                  let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4096)
            else { throw ShotsMediaError("The scratch recording has no readable audio.") }
            var peaks = [Double](repeating: 0, count: 96)
            while file.framePosition < file.length {
                let start = file.framePosition
                try file.read(into: buffer)
                guard buffer.frameLength > 0, let channels = buffer.floatChannelData else {
                    throw ShotsMediaError("The scratch recording has no readable audio.")
                }
                for frame in 0 ..< Int(buffer.frameLength) {
                    let fraction = Double(start + Int64(frame)) / Double(file.length)
                    let bin = min(Int(fraction * Double(peaks.count)), peaks.count - 1)
                    for channel in 0 ..< Int(format.channelCount) {
                        let amplitude = Double(abs(channels[channel][frame]))
                        if amplitude.isFinite { peaks[bin] = max(peaks[bin], min(amplitude, 1)) }
                    }
                }
            }
            return (Double(file.length) / format.sampleRate, peaks)
        }.value
    }
}

/// A fresh playback clock is used each time the timeline starts a shot or crosses a cut.
@MainActor public final class ScratchPlayback {
    private var players: [AVAudioPlayer] = []

    public init() {}

    public func stop() {
        players.forEach { $0.stop() }
        players.removeAll()
    }

    /// At a seek or cut, resume recordings already under the playhead and delay those ahead of it.
    static func cues(for shot: Shot, at frame: Int, endFrame: Int) -> [(
        recording: ScratchRecording,
        offset: Double,
        delay: Double
    )] {
        guard frame >= 0, frame < endFrame else { return [] }
        return shot.audioClips.compactMap { clip in
            guard clip.startFrame >= 0, clip.startFrame < endFrame else { return nil }
            let offset = FrameGrid.time(ofFrame: frame - clip.startFrame)
            guard offset < clip.recording.duration else { return nil }
            return (clip.recording, max(0, offset), max(0, -offset))
        }
    }

    public func play(shot: Shot, at frame: Int, endFrame: Int, in directory: URL?) throws {
        stop()
        let cues = Self.cues(for: shot, at: frame, endFrame: endFrame)
        guard !cues.isEmpty else { return }
        guard let directory else { throw ShotsMediaError("Open the project folder to play its scratch recordings.") }
        var scheduled: [(player: AVAudioPlayer, delay: Double)] = []
        for cue in cues {
            guard cue.recording.isValid else { throw ShotsMediaError("A scratch recording reference is invalid.") }
            let url = directory.appendingPathComponent(cue.recording.fileName)
            let player = try AVAudioPlayer(contentsOf: url)
            player.currentTime = cue.offset
            player.prepareToPlay()
            scheduled.append((player, cue.delay))
        }
        if let first = scheduled.first?.player {
            let now = first.deviceCurrentTime + 0.01
            for item in scheduled {
                item.player.play(atTime: now + item.delay)
            }
        }
        players = scheduled.map(\.player)
    }
}

@MainActor package enum ScratchAudioMix {
    /// Insert each recording on its own track so overlapping lines mix instead of pushing the next clip later.
    static func write(
        shots: [(shot: Shot, startFrame: Int, endFrame: Int)],
        sourceDirectory: URL?,
        to url: URL
    ) async throws -> Bool {
        guard let (composition, audioTracks) = try await composition(shots: shots, sourceDirectory: sourceDirectory)
        else {
            return false
        }
        try await export(composition, audioTracks: audioTracks, preset: AVAssetExportPresetAppleM4A, to: url, as: .m4a)
        return true
    }

    static func composition(
        shots: [(shot: Shot, startFrame: Int, endFrame: Int)], sourceDirectory: URL?
    ) async throws -> (AVMutableComposition, [AVMutableCompositionTrack])? {
        let clips = shots.flatMap { edit in
            edit.shot.audioClips.compactMap { clip -> (ScratchRecording, Int, Int)? in
                guard clip.startFrame >= 0, clip.startFrame < edit.endFrame - edit.startFrame else { return nil }
                return (clip.recording, edit.startFrame + clip.startFrame, edit.endFrame)
            }
        }
        guard !clips.isEmpty else { return nil }
        guard let sourceDirectory else { throw ShotsMediaError("Open the project folder to export its scratch audio.") }
        return try await composition(clips: clips.map { recording, start, end in
            guard recording.isValid else { throw ShotsMediaError("A scratch recording reference is invalid.") }
            return (sourceDirectory.appendingPathComponent(recording.fileName), start, end)
        })
    }

    private static func composition(clips: [(URL, Int, Int)]) async throws
        -> (AVMutableComposition, [AVMutableCompositionTrack]) {
        let composition = AVMutableComposition()
        var audioTracks: [AVMutableCompositionTrack] = []
        for (url, start, end) in clips {
            guard start >= 0, start < end else { throw ShotsMediaError("Place the sound within the shot.") }
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: .audio).first,
                  let track = composition.addMutableTrack(
                      withMediaType: .audio,
                      preferredTrackID: kCMPersistentTrackID_Invalid
                  )
            else { throw ShotsMediaError("The recording has no audio track.") }
            audioTracks.append(track)
            let range = try await source.load(.timeRange)
            let length = CMTime(value: CMTimeValue(end - start), timescale: CMTimeScale(FrameGrid.fps))
            try track.insertTimeRange(
                CMTimeRange(start: range.start, duration: min(range.duration, length)),
                of: source, at: CMTime(value: CMTimeValue(start), timescale: CMTimeScale(FrameGrid.fps))
            )
        }
        return (composition, audioTracks)
    }

    static func attach(
        shots: [(shot: Shot, startFrame: Int, endFrame: Int)],
        sourceDirectory: URL?, to videoURL: URL, output: URL
    ) async throws -> Bool {
        // Encode the overlapping recordings once. Mux the result with the original H.264 samples so the
        // animatic keeps every rendered frame, its presentation time, and the writer's BT.709 tags.
        let mix = output.deletingLastPathComponent().appendingPathComponent("scratch-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: mix) }
        guard try await write(shots: shots, sourceDirectory: sourceDirectory, to: mix) else { return false }

        try await attach(mix, to: videoURL, output: output)
        return true
    }

    package static func attach(
        sounds: [(url: URL, frame: Int, gain: Float)], frames: Int, to videoURL: URL, output: URL
    ) async throws {
        guard !sounds.isEmpty, sounds.allSatisfy({ (0 ... 1).contains($0.gain) }) else {
            throw ShotsMediaError("Choose sound and set its level.")
        }
        let mix = output.deletingLastPathComponent().appendingPathComponent("mix-\(UUID()).m4a")
        defer { try? FileManager.default.removeItem(at: mix) }
        let (audio, tracks) = try await composition(clips: sounds.map { ($0.url, $0.frame, frames) })
        try await export(
            audio, audioTracks: tracks, preset: AVAssetExportPresetAppleM4A, to: mix, as: .m4a,
            levels: sounds.map(\.gain)
        )
        try await attach(mix, to: videoURL, output: output)
    }

    private static func attach(_ mix: URL, to videoURL: URL, output: URL) async throws {
        let composition = AVMutableComposition()
        for (url, type) in [(videoURL, AVMediaType.video), (mix, AVMediaType.audio)] {
            let asset = AVURLAsset(url: url)
            guard let source = try await asset.loadTracks(withMediaType: type).first,
                  let track = composition.addMutableTrack(
                      withMediaType: type,
                      preferredTrackID: kCMPersistentTrackID_Invalid
                  )
            else { throw ShotsMediaError("The animatic video could not be read.") }
            let range = try await source.load(.timeRange)
            try track.insertTimeRange(range, of: source, at: range.start)
        }
        try await export(composition, audioTracks: [], preset: AVAssetExportPresetPassthrough, to: output, as: .mp4)
    }

    private static func export(
        _ composition: AVComposition, audioTracks: [AVMutableCompositionTrack], preset: String, to url: URL,
        as type: AVFileType, levels: [Float]? = nil
    ) async throws {
        guard let session = AVAssetExportSession(asset: composition, presetName: preset) else {
            throw ShotsMediaError("Shots couldn't prepare the scratch audio export.")
        }
        if !audioTracks.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioTracks.enumerated().map { index, track in
                let parameters = AVMutableAudioMixInputParameters(track: track)
                parameters.setVolume(levels?[index] ?? 1, at: .zero)
                return parameters
            }
            session.audioMix = mix
        }
        try await session.export(to: url, as: type)
    }
}
