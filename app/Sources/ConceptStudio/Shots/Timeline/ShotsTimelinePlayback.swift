import Foundation
import PrevisCore
import ShotsMedia

/// Shot playback loops. Scene playback runs the edit once.
enum ShotsTimelinePlayback {
    case shot, scene

    static func frame(startingAt first: Int, count: Int, elapsed: Double) -> Int {
        guard count > 0, elapsed.isFinite, elapsed >= 0 else { return 0 }
        let advances = (elapsed * Double(FrameGrid.fps)).truncatingRemainder(dividingBy: Double(count))
        return (max(0, first) % count + Int((advances + 1e-9).rounded(.down))) % count
    }
}

extension ShotsStore {
    /// A cut changes the selected shot. Only a new scene or an edit should restart the scene clock.
    var playbackTaskID: String? {
        switch playback {
        case .shot: "shot/\(currentShotID ?? "")/\(currentShot?.frameCount ?? 0)"
        case .scene: "scene/\(currentSceneID ?? "")/\(currentScene?.revision ?? 0)"
        case nil: nil
        }
    }

    func playTimeline() async {
        guard !Task.isCancelled, let taskID = playbackTaskID else { return }
        guard let scene = currentScene, let shot = currentShot else {
            isPlaying = false
            return
        }
        do {
            let cuts = playback == .scene ? try PrevisCutList(scene: scene) : nil
            let start = ContinuousClock.now, first = playhead
            let audio = ScratchPlayback()
            defer { audio.stop() }
            var nextAudioFrame = 0
            while !Task.isCancelled, playbackTaskID == taskID {
                let elapsed = start.duration(to: .now).components
                let seconds = Double(elapsed.seconds) + Double(elapsed.attoseconds) / 1e18
                let elapsedFrames = Int((seconds * Double(FrameGrid.fps) + 1e-9).rounded(.down))
                if let cuts {
                    presentSceneFrame(elapsedFrames, in: cuts)
                    if !isPlaying { return }
                } else {
                    playhead = ShotsTimelinePlayback.frame(startingAt: first, count: shot.frameCount, elapsed: seconds)
                }
                if elapsedFrames >= nextAudioFrame, let playingShot = currentShot {
                    let end = cuts == nil ? playingShot.frameCount : playingShot.editFrames
                    do {
                        try audio.play(shot: playingShot, at: playhead, endFrame: end, in: audioDirectory)
                    } catch {
                        onError?(error.localizedDescription)
                    }
                    // At the next cut or loop, seek to the displayed frame even if the clock woke late.
                    nextAudioFrame = elapsedFrames + end - playhead
                }
                try await Task.sleep(for: .nanoseconds(1_000_000_000 / FrameGrid.fps))
            }
        } catch is CancellationError {} catch {
            isPlaying = false
            onError?(error.localizedDescription)
        }
    }

    func presentSceneFrame(_ frame: Int, in cuts: PrevisCutList) {
        let displayed = min(frame, cuts.frameCount - 1)
        if let cut = cuts.cut(at: displayed) {
            if currentShotID != cut.shotID { selectShot(cut.shotID) }
            playhead = displayed - cut.startFrame
        }
        if frame >= cuts.frameCount { isPlaying = false }
    }
}
