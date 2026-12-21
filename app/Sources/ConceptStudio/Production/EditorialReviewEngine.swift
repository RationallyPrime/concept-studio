import AVFoundation
import ConceptCore
import Foundation
import Observation
import PrevisCore
import ShotsMedia

/// Drives the sticky editorial review player: cut playback by timecoded note with context, looping,
/// half speed, instant comparison to unused takes, reversible crop/trim/audio auditions,
/// independent per-note decisions, and stale-cut refusal. Never starts a render.
@MainActor
@Observable
final class EditorialReviewEngine {
    enum PlaybackMode: Equatable {
        case fullCut
        case noteInCut(noteID: UUID)
        case alternative(noteID: UUID, alternativeID: UUID)
    }

    /// Snapshot of a resolved placement matching the CLI's inspection contract (placement ID, shot ID,
    /// chosen take ID, half-open source frames, and 24 fps timeline frames).
    struct CutRow: Equatable, Identifiable {
        let placementID: UUID
        let shotID: ShotID
        let shotName: String
        let takeID: String?
        let inFrame: Int
        let outFrameExclusive: Int
        let sourceFrameCount: Int
        let timelineStartFrame: Int
        let timelineEndFrameExclusive: Int
        let crop: SceneCrop?
        let issue: String?

        var id: UUID {
            placementID
        }
    }

    let project: ProductionProject
    let scene: PrevisScene
    var edit: SceneEdit
    var cut: SceneCut
    var session: EditorialReviewSession
    var drift: EditorialCutDrift
    var revision: String

    let player = AVPlayer()
    private(set) var audioPlayer: AVPlayer?
    private(set) var activeMode: PlaybackMode = .fullCut
    private(set) var activeSourceLabel: String
    private(set) var activeWindow: Range<Int>
    private(set) var currentFrame = 0
    private(set) var currentTime = CMTime.zero
    private(set) var playing = false
    private(set) var halfSpeed = false
    private(set) var looping = false
    private(set) var activeCropAudition: EditorialAlternative.CropAudition?
    private(set) var activeAudioAudition: EditorialAlternative.AudioAudition?
    private(set) var activeTrimAudition: EditorialAlternative.TrimAudition?
    private(set) var activeAlternativeTakeID: UUID?
    private(set) var lastNotice: String?

    @ObservationIgnored private var timeObserver: Any?
    @ObservationIgnored var cutLoaded = false
    @ObservationIgnored private var loadedSourceTag = ""
    /// Measured clock of the alternate take in the player. Its window counts that take's own frames, at any
    /// cadence; nil while the 24 fps cut is loaded.
    @ObservationIgnored private(set) var activeTakeMedia: TakeMedia?
    /// Counts selections. A picture that finishes loading after a newer selection began is dropped.
    @ObservationIgnored private(set) var selectionGeneration = 0
    /// Whether the audition voice was last told to play, so playback only acts when it crosses a cue boundary.
    @ObservationIgnored private var auditionAudioSounding = false
    /// Set when review closes. Nothing is put in the player after that.
    @ObservationIgnored private var closed = false

    var playbackRate: Float {
        halfSpeed ? 0.5 : 1.0
    }

    var totalCutFrames: Int {
        max(1, EditorialReviewRevision.totalFrames(of: cut))
    }

    var cutRows: [CutRow] {
        zip(edit.placements, cut.placements).map { saved, resolved in
            let timeline = EditorialReviewRevision.timelineRange(of: resolved)
            return CutRow(
                placementID: saved.placementID,
                shotID: saved.shotID,
                shotName: resolved.name,
                takeID: edit.chosenTakeByShot[saved.shotID],
                inFrame: resolved.inFrame,
                outFrameExclusive: resolved.outFrameExclusive,
                sourceFrameCount: resolved.frameCount,
                timelineStartFrame: timeline.lowerBound,
                timelineEndFrameExclusive: timeline.upperBound,
                crop: saved.crop,
                issue: resolved.issue
            )
        }
    }

    init(
        project: ProductionProject,
        scene: PrevisScene,
        edit: SceneEdit,
        cut: SceneCut,
        session: EditorialReviewSession
    ) {
        self.project = project
        self.scene = scene
        self.edit = edit
        self.cut = cut
        self.session = session
        revision = (try? EditorialReviewRevision.digest(of: edit)) ?? ""
        drift = session.baseline.diff(against: edit, cut: cut, scene: scene)
        activeSourceLabel = "\(scene.name) · Full cut"
        let frames = max(1, EditorialReviewRevision.totalFrames(of: cut))
        activeWindow = 0 ..< frames
        player.actionAtItemEnd = .pause
        installObserver()
    }

    /// Closes review. A selection still loading is dropped when it arrives, and a later one is refused, so
    /// nothing plays behind the closed sheet with no time observer to stop it.
    func tearDown() {
        closed = true
        selectionGeneration += 1
        cutLoaded = false
        pause()
        if let timeObserver {
            player.removeTimeObserver(timeObserver)
            self.timeObserver = nil
        }
        player.replaceCurrentItem(with: nil)
        audioPlayer?.replaceCurrentItem(with: nil)
        audioPlayer = nil
    }

    static func open(
        project: ProductionProject,
        scene: PrevisScene,
        contextFrames: Int = FrameGrid.fps
    ) async throws -> EditorialReviewEngine {
        let edit = try project.edit(for: scene.id)
        let cut = try await project.resolveCut(scene: scene, edit: edit)
        let saved = try project.editorialReview(for: scene.id)
        let session: EditorialReviewSession = if let saved {
            saved
        } else {
            try EditorialReviewSession.builtFromCut(
                project: project, scene: scene, edit: edit, cut: cut, contextFrames: contextFrames
            )
        }
        let engine = EditorialReviewEngine(project: project, scene: scene, edit: edit, cut: cut, session: session)
        await engine.prepareCutPlayback()
        return engine
    }

    func prepareCutPlayback() async {
        do {
            let item = try await SceneMovie.playerItem(cut)
            player.replaceCurrentItem(with: item)
            cutLoaded = true
            loadedSourceTag = "cut:\(revision)"
            clearAuditionState()
            activeMode = .fullCut
            activeWindow = 0 ..< totalCutFrames
            activeSourceLabel = "\(scene.name) · Full cut"
            seekToFrame(0)
        } catch {
            lastNotice = StudioSession.describe(error)
        }
    }

    func playFullCut(autoplay: Bool = false) async {
        pause()
        guard await ensureCutLoaded(for: beginSelection()) else { return }
        clearAuditionState()
        activeMode = .fullCut
        activeWindow = 0 ..< totalCutFrames
        activeSourceLabel = "\(scene.name) · Full cut"
        seekToFrame(0)
        if autoplay { play() }
    }

    func selectNote(_ noteID: UUID, autoplay: Bool = false) async {
        guard let note = locatedNote(noteID) else { return }
        pause()
        guard await ensureCutLoaded(for: beginSelection()) else { return }
        clearAuditionState()
        activeMode = .noteInCut(noteID: noteID)
        activeWindow = note.playbackWindow(cutFrameCount: totalCutFrames)
        activeSourceLabel = "Note \(note.ordinal) · \(note.title) · In the cut"
        seekToFrame(activeWindow.lowerBound)
        if autoplay { play() }
    }

    func selectAlternative(_ alternativeID: UUID, in noteID: UUID, autoplay: Bool = false) async {
        guard let note = locatedNote(noteID),
              let alternative = note.alternatives.first(where: { $0.id == alternativeID }), !closed else { return }
        pause()
        lastNotice = nil
        let selection = beginSelection()
        switch alternative {
        case let .unusedTake(alt):
            loadUnusedTake(alt, for: note, autoplay: autoplay)
        case let .cropAudition(alt):
            await loadCropAudition(alt, for: note, autoplay: autoplay, selection: selection)
        case let .trimAudition(alt):
            await loadTrimAudition(alt, for: note, autoplay: autoplay, selection: selection)
        case let .audioAudition(alt):
            await loadAudioAudition(alt, for: note, autoplay: autoplay, selection: selection)
        case let .proposedRepair(repair):
            guard await ensureCutLoaded(for: selection) else { return }
            clearAuditionState()
            activeMode = .alternative(noteID: noteID, alternativeID: alternativeID)
            activeWindow = note.playbackWindow(cutFrameCount: totalCutFrames)
            activeSourceLabel = "Proposed repair (needs render) · \(repair.label)"
            seekToFrame(activeWindow.lowerBound)
            if autoplay { play() }
        }
    }

    func replayActiveWindow() {
        seekToFrame(activeWindow.lowerBound)
        play()
    }

    func play() {
        if currentFrame >= activeWindow.upperBound - 1 {
            seekToFrame(activeWindow.lowerBound)
        }
        player.rate = playbackRate
        syncAuditionAudio(playing: true)
        playing = true
    }

    func pause() {
        player.pause()
        audioPlayer?.pause()
        auditionAudioSounding = false
        playing = false
    }

    func togglePlayPause() {
        if playing { pause() } else { play() }
    }

    func toggleHalfSpeed() {
        halfSpeed.toggle()
        if playing {
            player.rate = playbackRate
            syncAuditionAudio(playing: true)
        }
    }

    func toggleLooping() {
        looping.toggle()
    }

    func step(_ delta: Int) {
        pause()
        let upper = max(activeWindow.lowerBound, activeWindow.upperBound - 1)
        let next = min(max(activeWindow.lowerBound, currentFrame + delta), upper)
        seekToFrame(next)
    }

    func scrub(to frame: Int) {
        pause()
        let upper = max(activeWindow.lowerBound, activeWindow.upperBound - 1)
        let clamped = min(max(activeWindow.lowerBound, frame), upper)
        seekToFrame(clamped)
    }

    /// Deterministic boundary check used both by periodic playback ticks and by unit tests.
    func handlePlaybackTime(_ time: CMTime) {
        guard time.isNumeric else { return }
        currentTime = time
        currentFrame = max(0, frame(at: time))
        guard playing else { return }
        guard time >= playerTime(ofFrame: activeWindow.upperBound) else {
            if let audio = activeAudioAudition, audio.timelineRange.contains(currentFrame) != auditionAudioSounding {
                syncAuditionAudio(playing: true)
            }
            return
        }
        if looping {
            seekToFrame(activeWindow.lowerBound)
            player.rate = playbackRate
            syncAuditionAudio(playing: true)
        } else {
            pause()
            seekToFrame(max(activeWindow.lowerBound, activeWindow.upperBound - 1))
        }
    }

    private func beginSelection() -> Int {
        selectionGeneration += 1
        return selectionGeneration
    }

    /// Puts the saved cut in the player for `selection`. False when it could not be loaded, or a newer
    /// selection began meanwhile: the caller then leaves the player and the selection as they are.
    private func ensureCutLoaded(for selection: Int) async -> Bool {
        guard !closed else { return false }
        let expectedTag = "cut:\(revision)"
        if cutLoaded, loadedSourceTag == expectedTag {
            player.isMuted = false
            return true
        }
        do {
            let item = try await SceneMovie.playerItem(cut)
            guard selection == selectionGeneration else { return false }
            player.replaceCurrentItem(with: item)
            player.isMuted = false
            cutLoaded = true
            loadedSourceTag = expectedTag
        } catch {
            if selection == selectionGeneration { lastNotice = StudioSession.describe(error) }
            return false
        }
        return true
    }

    private func installObserver() {
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(value: 1, timescale: 24), queue: .main
        ) { [weak self] instant in
            MainActor.assumeIsolated {
                self?.handlePlaybackTime(instant)
            }
        }
    }
}

private extension EditorialReviewEngine {
    func loadUnusedTake(
        _ alt: EditorialAlternative.UnusedTake,
        for note: EditorialReviewNote,
        autoplay: Bool
    ) {
        do {
            let take = try project.take(sceneID: scene.id, shotID: alt.shotID, id: alt.takeID)
            guard let output = take.completedMovie, let media = output.media else {
                throw StudioError.message("This alternate take has no delivered movie.")
            }
            let url = try project.reviewMovieURL(output, sceneID: scene.id, shotID: alt.shotID, takeID: alt.takeID)
            player.replaceCurrentItem(with: AVPlayerItem(url: url))
            clearAuditionState()
            activeAlternativeTakeID = alt.takeID
            activeTakeMedia = media
            loadedSourceTag = "take:\(alt.takeID.uuidString)"
            cutLoaded = false
            activeMode = .alternative(noteID: note.id, alternativeID: alt.id)

            let start = max(0, min(alt.sourceStartFrame ?? 0, max(0, media.frameCount - 1)))
            let end = max(start + 1, min(alt.sourceEndFrameExclusive ?? media.frameCount, media.frameCount))
            activeWindow = start ..< end
            activeSourceLabel = "Note \(note.ordinal) · \(alt.label)"
            seekToFrame(start)
            if autoplay { play() }
        } catch {
            lastNotice = StudioSession.describe(error)
        }
    }

    func loadCropAudition(
        _ alt: EditorialAlternative.CropAudition,
        for note: EditorialReviewNote,
        autoplay: Bool,
        selection: Int
    ) async {
        do {
            let previewEdit = try applyCrop(alt, to: edit, cut: cut)
            let previewCut = try await project.resolveCut(scene: scene, edit: previewEdit).withCanvas(cut.size)
            let item = try await SceneMovie.playerItem(previewCut)
            guard selection == selectionGeneration else { return }
            player.replaceCurrentItem(with: item)
            clearAuditionState()
            activeCropAudition = alt
            loadedSourceTag = "crop:\(alt.id.uuidString)"
            cutLoaded = false
            activeMode = .alternative(noteID: note.id, alternativeID: alt.id)
            activeWindow = note.playbackWindow(cutFrameCount: EditorialReviewRevision.totalFrames(of: previewCut))
            activeSourceLabel = "Audition · \(alt.label) (not saved)"
            seekToFrame(activeWindow.lowerBound)
            if autoplay { play() }
        } catch {
            guard selection == selectionGeneration else { return }
            lastNotice = StudioSession.describe(error)
        }
    }

    func loadTrimAudition(
        _ alt: EditorialAlternative.TrimAudition,
        for note: EditorialReviewNote,
        autoplay: Bool,
        selection: Int
    ) async {
        do {
            guard let resolved = cut.placements.first(where: { $0.id == alt.placementID }) else {
                throw StudioError.message("This placement is no longer in the cut.")
            }
            var previewEdit = edit
            try previewEdit.trim(
                alt.placementID,
                first: alt.inFrame,
                last: alt.outFrameExclusive - 1,
                frameCount: resolved.frameCount
            )
            let previewCut = try await project.resolveCut(scene: scene, edit: previewEdit).withCanvas(cut.size)
            let item = try await SceneMovie.playerItem(previewCut)
            guard selection == selectionGeneration else { return }
            player.replaceCurrentItem(with: item)
            clearAuditionState()
            activeTrimAudition = alt
            loadedSourceTag = "trim:\(alt.id.uuidString)"
            cutLoaded = false
            activeMode = .alternative(noteID: note.id, alternativeID: alt.id)
            let previewFrames = EditorialReviewRevision.totalFrames(of: previewCut)
            if let moved = previewCut.placements.first(where: { $0.id == alt.placementID }) {
                let span = EditorialReviewRevision.timelineRange(of: moved)
                let start = max(0, span.lowerBound - note.contextBeforeFrames)
                let end = min(previewFrames, span.upperBound + note.contextAfterFrames)
                activeWindow = start ..< max(start + 1, end)
            } else {
                activeWindow = note.playbackWindow(cutFrameCount: previewFrames)
            }
            activeSourceLabel = "Audition · \(alt.label) (not saved)"
            seekToFrame(activeWindow.lowerBound)
            if autoplay { play() }
        } catch {
            guard selection == selectionGeneration else { return }
            lastNotice = StudioSession.describe(error)
        }
    }

    func loadAudioAudition(
        _ alt: EditorialAlternative.AudioAudition,
        for note: EditorialReviewNote,
        autoplay: Bool,
        selection: Int
    ) async {
        do {
            guard let url = ReferenceAssetPaths.confinedURL(
                relativePath: alt.relativeAudioPath, in: project.directory
            ), FileManager.default.isReadableFile(atPath: url.path) else {
                throw StudioError.message(
                    "Restore the audition audio file (\(alt.relativeAudioPath)) inside the production."
                )
            }
            guard await ensureCutLoaded(for: selection) else { return }
            clearAuditionState()
            let voice = AVPlayer(playerItem: AVPlayerItem(url: url))
            voice.actionAtItemEnd = .pause
            audioPlayer = voice
            activeAudioAudition = alt
            player.isMuted = alt.muteCutAudio
            activeMode = .alternative(noteID: note.id, alternativeID: alt.id)
            activeWindow = note.playbackWindow(cutFrameCount: totalCutFrames)
            activeSourceLabel = "Audition · \(alt.label) (not saved)"
            seekToFrame(activeWindow.lowerBound)
            if autoplay { play() }
        } catch {
            lastNotice = StudioSession.describe(error)
        }
    }

    func clearAuditionState() {
        player.isMuted = false
        audioPlayer?.pause()
        audioPlayer = nil
        auditionAudioSounding = false
        activeTakeMedia = nil
        activeCropAudition = nil
        activeAudioAudition = nil
        activeTrimAudition = nil
        activeAlternativeTakeID = nil
    }

    func seekToFrame(_ frame: Int) {
        let target = playerTime(ofFrame: max(0, frame))
        currentFrame = max(0, frame)
        currentTime = target
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        syncAuditionAudio(playing: playing)
    }

    func syncAuditionAudio(playing shouldPlay: Bool) {
        guard let audio = activeAudioAudition, let voice = audioPlayer else { return }
        let offsetFrames = max(0, currentFrame - audio.timelineStartFrame)
        voice.seek(to: TakeReviewTiming.shotTime(offsetFrames), toleranceBefore: .zero, toleranceAfter: .zero)
        auditionAudioSounding = shouldPlay && audio.timelineRange.contains(currentFrame)
        if auditionAudioSounding {
            voice.rate = playbackRate
        } else {
            voice.pause()
        }
    }

    /// Where the loaded movie presents `frame`: the cut on its 24 fps grid, an alternate take at its measured
    /// timestamps. A frame past the take's last one is the take's end.
    func playerTime(ofFrame frame: Int) -> CMTime {
        guard let media = activeTakeMedia, let first = media.presentationTimes.first else {
            return TakeReviewTiming.shotTime(frame)
        }
        guard frame < media.presentationTimes.count else {
            return CMTime(seconds: first + media.durationSeconds, preferredTimescale: 600_000_000)
        }
        return media.time(ofSourceFrame: frame)
    }

    /// The frame the loaded movie shows at `time`, on the same clock as `playerTime(ofFrame:)`.
    func frame(at time: CMTime) -> Int {
        guard let media = activeTakeMedia, !media.presentationTimes.isEmpty else {
            return Int(time.convertScale(Int32(FrameGrid.fps), method: .roundTowardZero).value)
        }
        // The player reports times in the movie's own timescale, which can sit a hair before the measured stamp.
        return media.presentationTimes.lastIndex { $0 <= time.seconds + 0.0005 } ?? 0
    }
}
