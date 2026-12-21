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

@MainActor
protocol VoicePlaybackBackend: AnyObject {
    func load(url: URL) throws -> (duration: Double, sampleRate: Double, length: AVAudioFramePosition)
    func setGainDB(_ gainDB: Double)
    func schedule(from frame: AVAudioFramePosition, onComplete: @escaping @MainActor () -> Void)
    func startAndPlay() throws
    func pause()
    func stopNode()
    func stopAll()
    func playedFramesSinceSchedule() -> AVAudioFramePosition?
}

@MainActor
final class AVAudioEngineVoicePlaybackBackend: VoicePlaybackBackend {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var eqNode: AVAudioUnitEQ?
    private var audioFile: AVAudioFile?

    func load(url: URL) throws -> (duration: Double, sampleRate: Double, length: AVAudioFramePosition) {
        stopAll()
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
        return (Double(file.length) / sampleRate, sampleRate, file.length)
    }

    func setGainDB(_ gainDB: Double) {
        eqNode?.globalGain = Float(gainDB)
    }

    func schedule(from frame: AVAudioFramePosition, onComplete: @escaping @MainActor () -> Void) {
        guard let file = audioFile, let node = playerNode else { return }
        let remaining = max(0, file.length - frame)
        guard remaining > 0 else { return }
        node.scheduleSegment(
            file,
            startingFrame: frame,
            frameCount: AVAudioFrameCount(remaining),
            at: nil,
            completionCallbackType: .dataPlayedBack
        ) { _ in
            Task { @MainActor in onComplete() }
        }
    }

    func startAndPlay() throws {
        guard let engine, let node = playerNode else { return }
        if !engine.isRunning { try engine.start() }
        node.play()
    }

    func pause() {
        playerNode?.pause()
    }

    func stopNode() {
        playerNode?.stop()
    }

    func stopAll() {
        playerNode?.stop()
        engine?.stop()
        engine = nil
        playerNode = nil
        eqNode = nil
        audioFile = nil
    }

    func playedFramesSinceSchedule() -> AVAudioFramePosition? {
        guard let node = playerNode,
              let nodeTime = node.lastRenderTime,
              let playerTime = node.playerTime(forNodeTime: nodeTime) else { return nil }
        return playerTime.sampleTime
    }
}

/// Loudness-matched audio player for auditioning and comparing voice recordings.
@MainActor @Observable
final class VoiceCastingPlayer {
    private(set) var isPlaying = false
    private(set) var hasFinished = false
    private(set) var activeRecordingID: UUID?
    private(set) var currentTime = 0.0
    private(set) var duration = 0.0
    private(set) var appliedGainDB = 0.0
    private(set) var errorMessage: String?

    var matchedLevelEnabled = true {
        didSet { applyGain() }
    }

    @ObservationIgnored var onPlaybackFinished: (@MainActor (UUID) -> Void)?

    @ObservationIgnored private let backend: any VoicePlaybackBackend
    @ObservationIgnored private var activeFormat: VoiceAudioMetadata?
    @ObservationIgnored private var sampleRate = 0.0
    @ObservationIgnored private var totalFrames: AVAudioFramePosition = 0
    @ObservationIgnored private var segmentStartFrame: AVAudioFramePosition = 0
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var meterTask: Task<Void, Never>?

    init(backend: (any VoicePlaybackBackend)? = nil) {
        self.backend = backend ?? AVAudioEngineVoicePlaybackBackend()
    }

    var isPaused: Bool {
        !isPlaying && !hasFinished && activeRecordingID != nil && totalFrames > 0
    }

    func play(url: URL, recordingID: UUID, audioFormat: VoiceAudioMetadata) {
        stop()
        errorMessage = nil
        do {
            let loaded = try backend.load(url: url)
            activeFormat = audioFormat
            activeRecordingID = recordingID
            duration = loaded.duration
            sampleRate = loaded.sampleRate
            totalFrames = loaded.length
            currentTime = 0
            segmentStartFrame = 0
            hasFinished = false
            applyGain()
            scheduleFrom(frame: 0, recordingID: recordingID)
            try backend.startAndPlay()
            isPlaying = true
            startProgressLoop()
        } catch {
            stop()
            errorMessage = StudioSession.describe(error)
        }
    }

    func togglePlayPause(url: URL, recordingID: UUID, audioFormat: VoiceAudioMetadata) {
        if activeRecordingID == recordingID, totalFrames > 0 {
            if isPlaying {
                backend.pause()
                isPlaying = false
                meterTask?.cancel()
                meterTask = nil
            } else if hasFinished {
                do {
                    generation &+= 1
                    backend.stopNode()
                    segmentStartFrame = 0
                    currentTime = 0
                    hasFinished = false
                    applyGain()
                    scheduleFrom(frame: 0, recordingID: recordingID)
                    try backend.startAndPlay()
                    isPlaying = true
                    startProgressLoop()
                } catch {
                    errorMessage = StudioSession.describe(error)
                }
            } else {
                do {
                    try backend.startAndPlay()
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
        guard let recordingID = activeRecordingID, sampleRate > 0, totalFrames > 0 else { return }
        let clamped = min(max(0, seconds), duration)
        let targetFrame = min(totalFrames - 1, AVAudioFramePosition((clamped * sampleRate).rounded()))
        let wasPlaying = isPlaying
        generation &+= 1
        backend.stopNode()
        segmentStartFrame = targetFrame
        currentTime = clamped
        hasFinished = false
        scheduleFrom(frame: targetFrame, recordingID: recordingID)
        if wasPlaying {
            do {
                try backend.startAndPlay()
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
        backend.stopAll()
        activeFormat = nil
        activeRecordingID = nil
        sampleRate = 0
        totalFrames = 0
        isPlaying = false
        hasFinished = false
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
        backend.setGainDB(gain)
    }

    private func scheduleFrom(frame: AVAudioFramePosition, recordingID: UUID) {
        let currentGeneration = generation
        backend.schedule(from: frame) { [weak self] in
            self?.handleSegmentCompletion(generation: currentGeneration, recordingID: recordingID)
        }
    }

    private func handleSegmentCompletion(generation finishedGeneration: Int, recordingID: UUID) {
        guard finishedGeneration == generation, activeRecordingID == recordingID else { return }
        isPlaying = false
        hasFinished = true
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
        guard sampleRate > 0, let sampleTime = backend.playedFramesSinceSchedule() else { return }
        let playedFrames = segmentStartFrame + sampleTime
        currentTime = min(duration, max(0, Double(playedFrames) / sampleRate))
    }
}
