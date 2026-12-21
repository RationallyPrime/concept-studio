import AVFoundation
import ConceptCore
import Foundation
import Observation

/// Computes playback gain in dB so recordings from different providers play at matched loudness
/// without clipping.
enum VoiceLoudnessMatcher {
    static let targetLUFS = -16.0
    static let maxPeakDBFS = -1.0
    static let minGainDB = -24.0
    static let maxGainDB = 18.0

    static func gainDB(
        integratedLUFS: Double?,
        peakDBFS: Double?,
        targetLUFS: Double = targetLUFS
    ) -> Double {
        guard let integratedLUFS, integratedLUFS.isFinite else { return 0 }
        var gain = targetLUFS - integratedLUFS
        if let peakDBFS, peakDBFS.isFinite {
            gain = min(gain, maxPeakDBFS - peakDBFS)
        }
        return min(maxGainDB, max(minGainDB, gain))
    }

    static func gainDB(for format: VoiceAudioMetadata, targetLUFS: Double = targetLUFS) -> Double {
        gainDB(integratedLUFS: format.integratedLUFS, peakDBFS: format.peakDBFS, targetLUFS: targetLUFS)
    }

    static func linearGain(forGainDB db: Double) -> Float {
        Float(pow(10.0, db / 20.0))
    }

    static func formattedGain(_ db: Double) -> String {
        if abs(db) < 0.05 { return "0.0 dB" }
        return String(format: "%+.1f dB", db)
    }
}

/// Loudness-matched audio player for auditioning and comparing voice recordings.
@MainActor @Observable
final class VoiceCastingPlayer {
    private(set) var isPlaying = false
    private(set) var activeRecordingID: UUID?
    private(set) var currentTime = 0.0
    private(set) var duration = 0.0
    private(set) var appliedGainDB = 0.0
    private(set) var errorMessage: String?

    var matchedLevelEnabled = true {
        didSet { applyGain() }
    }

    @ObservationIgnored var onPlaybackFinished: (@MainActor (UUID) -> Void)?

    @ObservationIgnored private var engine: AVAudioEngine?
    @ObservationIgnored private var playerNode: AVAudioPlayerNode?
    @ObservationIgnored private var eqNode: AVAudioUnitEQ?
    @ObservationIgnored private var audioFile: AVAudioFile?
    @ObservationIgnored private var activeFormat: VoiceAudioMetadata?
    @ObservationIgnored private var segmentStartFrame: AVAudioFramePosition = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var meterTask: Task<Void, Never>?

    var isPaused: Bool {
        !isPlaying && activeRecordingID != nil && audioFile != nil
    }

    func play(url: URL, recordingID: UUID, audioFormat: VoiceAudioMetadata) {
        stop()
        errorMessage = nil
        do {
            let file = try AVAudioFile(forReading: url)
            let sampleRate = file.processingFormat.sampleRate
            guard sampleRate > 0, file.length > 0 else {
                throw StudioError.message("This audio recording contains no playable samples.")
            }
            let engine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            let eq = AVAudioUnitEQ(numberOfBands: 0)
            engine.attach(node)
            engine.attach(eq)
            engine.connect(node, to: eq, format: file.processingFormat)
            engine.connect(eq, to: engine.mainMixerNode, format: file.processingFormat)

            self.engine = engine
            playerNode = node
            eqNode = eq
            audioFile = file
            activeFormat = audioFormat
            activeRecordingID = recordingID
            duration = Double(file.length) / sampleRate
            currentTime = 0
            segmentStartFrame = 0
            applyGain()

            try engine.start()
            scheduleFrom(frame: 0, recordingID: recordingID)
            node.play()
            isPlaying = true
            startProgressLoop()
        } catch {
            stop()
            errorMessage = StudioSession.describe(error)
        }
    }

    func togglePlayPause(url: URL, recordingID: UUID, audioFormat: VoiceAudioMetadata) {
        if activeRecordingID == recordingID, let node = playerNode, audioFile != nil {
            if isPlaying {
                node.pause()
                isPlaying = false
                meterTask?.cancel()
                meterTask = nil
            } else {
                do {
                    if engine?.isRunning == false { try engine?.start() }
                    node.play()
                    isPlaying = true
                    startProgressLoop()
                } catch {
                    errorMessage = StudioSession.describe(error)
                }
            }
            return
        }
        play(url: url, recordingID: recordingID, audioFormat: audioFormat)
    }

    func seek(to seconds: Double) {
        guard let file = audioFile, let node = playerNode, let recordingID = activeRecordingID else { return }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0, file.length > 0 else { return }
        let clamped = min(max(0, seconds), duration)
        let targetFrame = min(file.length - 1, AVAudioFramePosition((clamped * sampleRate).rounded()))
        let wasPlaying = isPlaying
        generation &+= 1
        node.stop()
        segmentStartFrame = targetFrame
        currentTime = clamped
        scheduleFrom(frame: targetFrame, recordingID: recordingID)
        if wasPlaying {
            do {
                if engine?.isRunning == false { try engine?.start() }
                node.play()
                isPlaying = true
                startProgressLoop()
            } catch {
                errorMessage = StudioSession.describe(error)
            }
        }
    }

    func stop() {
        generation &+= 1
        meterTask?.cancel()
        meterTask = nil
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        eqNode = nil
        audioFile = nil
        activeFormat = nil
        activeRecordingID = nil
        isPlaying = false
        currentTime = 0
        duration = 0
        appliedGainDB = 0
        segmentStartFrame = 0
    }

    private func applyGain() {
        guard let format = activeFormat else {
            appliedGainDB = 0
            return
        }
        let gain = matchedLevelEnabled ? VoiceLoudnessMatcher.gainDB(for: format) : 0
        appliedGainDB = gain
        eqNode?.globalGain = Float(gain)
    }

    private func scheduleFrom(frame: AVAudioFramePosition, recordingID: UUID) {
        guard let file = audioFile, let node = playerNode else { return }
        let remaining = max(0, file.length - frame)
        guard remaining > 0 else { return }
        let currentGeneration = generation
        node.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { [weak self] _ in
            Task { @MainActor in
                self?.handleSegmentCompletion(generation: currentGeneration, recordingID: recordingID)
            }
        }
    }

    private func handleSegmentCompletion(generation finishedGeneration: Int, recordingID: UUID) {
        guard finishedGeneration == generation, activeRecordingID == recordingID else { return }
        isPlaying = false
        currentTime = duration
        meterTask?.cancel()
        meterTask = nil
        onPlaybackFinished?(recordingID)
    }

    private func startProgressLoop() {
        meterTask?.cancel()
        meterTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(60))
                guard let self, isPlaying else { break }
                updateCurrentTime()
            }
        }
    }

    private func updateCurrentTime() {
        guard let node = playerNode,
              let file = audioFile,
              let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime) else { return }
        let sampleRate = file.processingFormat.sampleRate
        guard sampleRate > 0 else { return }
        let playedFrames = segmentStartFrame + playerTime.sampleTime
        currentTime = min(duration, max(0, Double(playedFrames) / sampleRate))
    }
}
