@testable import ConceptStudio
import PrevisCore
import Testing

@Suite("Shots timeline playback clock")
struct ShotsTimelinePlaybackTests {
    @Test func aDelayedWakeUsesElapsedTimeRatherThanOneFramePerCallback() {
        #expect(ShotsTimelinePlayback.frame(startingAt: 0, count: 124, elapsed: 1.1) == 26)
        #expect(ShotsTimelinePlayback.frame(startingAt: 0, count: 124, elapsed: 0.04) == 0)
        #expect(ShotsTimelinePlayback.frame(startingAt: 0, count: 124, elapsed: 1.0 / 24) == 1)
    }

    @Test func theFinalFrameIsPresentedBeforeLoopingFromAnyStartingFrame() {
        #expect(ShotsTimelinePlayback.frame(startingAt: 20, count: 22, elapsed: 0) == 20)
        #expect(ShotsTimelinePlayback.frame(startingAt: 20, count: 22, elapsed: 1.0 / 24) == 21)
        #expect(ShotsTimelinePlayback.frame(startingAt: 20, count: 22, elapsed: 2.0 / 24) == 0)
        #expect(ShotsTimelinePlayback.frame(startingAt: 20, count: 22, elapsed: 0.5) == 10)
    }

    @Test @MainActor func scenePlaybackStartsAtTheFirstCutAndChangesTheShotCameraAtTheBoundary() throws {
        let store = try twoShotStore()
        let scene = try #require(store.currentScene)
        let cuts = try PrevisCutList(scene: scene)
        let before = store.document
        store.selectShot(scene.shots[1].id)
        store.playhead = 12
        store.playback = .scene

        for (index, expectedShot, localFrame) in [(0, 0, 0), (1, 0, 1), (2, 1, 0), (4, 1, 2)] {
            store.presentSceneFrame(index, in: cuts)
            let camera = try #require(ShotCameraRenderRequest.make(from: store))
            #expect(camera.shotID == scene.shots[expectedShot].id)
            #expect(camera.frame.index == localFrame)
            #expect(store.isPlaying)
        }
        // A late wake after the final cut must still leave its last frame on screen.
        store.presentSceneFrame(10, in: cuts)
        #expect(!store.isPlaying)
        #expect(store.playhead == 2)
        #expect(store.currentShotID == scene.shots[1].id)
        #expect(store.document == before)
    }

    @Test @MainActor func sceneTransportRunsThroughTheCutAndStops() async throws {
        let store = try twoShotStore()
        let last = try #require(store.currentScene?.shots.last)
        store.playback = .scene
        store.toggleShotsPlayback()
        #expect(!store.isPlaying)
        store.playback = .scene
        await store.playTimeline()
        #expect(!store.isPlaying)
        #expect(store.currentShotID == last.id)
        #expect(store.playhead == last.editFrames - 1)
    }

    @MainActor private func twoShotStore() throws -> ShotsStore {
        let store = try ShotsStore(
            catalog: ContentCatalog.bundled(),
            document: ShotsSamples.twoPersonWalk(),
            saveURL: nil
        )
        let first = try #require(store.currentShotID)
        let second = try store.copyShot(first)
        try store.perform([.setEditFrameCount(first, 2), .setEditFrameCount(second, 3)])
        return store
    }
}
