import CoreMedia
import PrevisCore
import ShotsMedia
import SwiftUI

extension SceneCut.Placement {
    /// The shot's own frame on screen at a moment of the scene.
    func boardFrame(at time: CMTime) -> Int {
        let into = time > offset
            ? Int((time - offset).convertScale(Int32(FrameGrid.fps), method: .roundTowardZero).value) : 0
        return min(inFrame + into, max(inFrame, outFrameExclusive - 1))
    }
}

/// Draws a shot's blocking at the playhead. While one frame is being drawn, newer requests replace each other, so a
/// busy Mac skips frames and never falls behind the cut.
@MainActor @Observable
final class SceneBoardPlayback {
    struct Frame: Equatable {
        let placement: UUID
        let shot: ShotID
        let sceneRevision: Int
        let index: Int
    }

    private(set) var shown: (frame: Frame, image: CGImage)?
    @ObservationIgnored private var wanted: Frame?
    /// Makes the drawer for the frame wanted now, so a changed scene is never drawn by an older one. Held only while
    /// drawing, because it can reach the open project.
    @ObservationIgnored private var makeDrawer: ((ShotID) -> StoryboardFrames.Drawer?)?
    @ObservationIgnored private var drawing: Task<Void, Never>?
    @ObservationIgnored private var drawer: (shot: ShotID, sceneRevision: Int, draws: StoryboardFrames.Drawer?)?

    /// The frame to show, or nil when a take or a still is on screen.
    func show(_ frame: Frame?, making makeDrawer: @escaping @MainActor (ShotID) -> StoryboardFrames.Drawer?) {
        wanted = frame
        if frame == nil {
            self.makeDrawer = nil
            drawer = nil
        } else {
            self.makeDrawer = makeDrawer
        }
        if shown?.frame.placement != frame?.placement || shown?.frame.sceneRevision != frame?.sceneRevision {
            shown = nil
        }
        guard frame != nil, drawing == nil else { return }
        drawing = Task {
            while let next = wanted, next != shown?.frame {
                if drawer?.shot != next.shot || drawer?.sceneRevision != next.sceneRevision {
                    drawer = (next.shot, next.sceneRevision, self.makeDrawer?(next.shot))
                }
                let image = await drawer?.draws?.image(next.index)
                // The playhead can leave the shot while its frame is drawn.
                guard wanted?.placement == next.placement, wanted?.sceneRevision == next.sceneRevision else { continue }
                guard let image else { break }
                shown = (next, image)
            }
            drawing = nil
            self.makeDrawer = nil
        }
    }

    // periphery:ignore - tests wait for the drawing with it
    /// Returns when nothing is left to draw.
    func settle() async {
        await drawing?.value
    }
}
