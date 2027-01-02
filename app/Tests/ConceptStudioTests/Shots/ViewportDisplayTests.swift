import AppKit
@testable import ConceptStudio
import CoreGraphics
import Foundation
import PrevisCore
import RealityKit
import ShotsMedia
import SwiftUI
import Testing

private let viewportRenderingEnabled = ShotFrameRenderer.isAvailable
    && ProcessInfo.processInfo.environment["SHOTS_SKIP_RENDER"] == nil

@Suite("Viewport gestures, scene clearing and snapshots")
struct ViewportDisplayTests {
    @Test func verticalAndNearVerticalTrackpadScrollStayInPanModeWhileMouseWheelDollies() {
        let size = PixelSize(width: 800, height: 600)

        // Purely vertical trackpad two-finger scroll (scrollingDeltaX == 0, hasPreciseScrollingDeltas == true)
        // must pan the target without altering distance.
        var verticalTrackpadCamera = EditorCamera.defaultView
        let initialDistance = verticalTrackpadCamera.distance
        let initialTarget = verticalTrackpadCamera.target
        ViewportCameraGestures.applyScrollOrTrackpad(
            to: &verticalTrackpadCamera,
            scrollingDeltaX: 0,
            scrollingDeltaY: 24,
            hasPreciseScrollingDeltas: true,
            optionPressed: false,
            viewportSize: size
        )
        #expect(verticalTrackpadCamera.distance == initialDistance)
        #expect(verticalTrackpadCamera.target != initialTarget)
        #expect(verticalTrackpadCamera.target.y > initialTarget.y)

        // Near-vertical trackpad sequence where scrollingDeltaX crosses above and below 0.01
        // must remain in pan mode across every sample and never dolly.
        var nearVerticalCamera = EditorCamera.defaultView
        let deltaXSamples: [CGFloat] = [0.0, 0.004, -0.008, 0.015, 0.0]
        for deltaX in deltaXSamples {
            let previousTarget = nearVerticalCamera.target
            ViewportCameraGestures.applyScrollOrTrackpad(
                to: &nearVerticalCamera,
                scrollingDeltaX: deltaX,
                scrollingDeltaY: 12,
                hasPreciseScrollingDeltas: true,
                optionPressed: false,
                viewportSize: size
            )
            #expect(nearVerticalCamera.distance == initialDistance)
            #expect(nearVerticalCamera.target.y > previousTarget.y)
        }

        // Discrete mouse wheel (hasPreciseScrollingDeltas == false) dollies along distance without panning target.
        var wheelCamera = EditorCamera.defaultView
        ViewportCameraGestures.applyScrollOrTrackpad(
            to: &wheelCamera,
            scrollingDeltaX: 0,
            scrollingDeltaY: 12,
            hasPreciseScrollingDeltas: false,
            optionPressed: false,
            viewportSize: size
        )
        #expect(wheelCamera.distance < initialDistance)
        #expect(wheelCamera.target == initialTarget)
    }

    @Test @MainActor func appKitHitTestingRoutesScrollAndDragEventsThroughViewportOverlay() throws {
        let store = try makeSampleStore()
        let (window, host) = mountViewport(store: store, size: CGSize(width: 640, height: 480))
        defer { closeOffscreenWindow(window) }
        let hitPoint = CGPoint(x: 320, y: 240)
        let hitView = try #require(host.hitTest(hitPoint))
        let captureView = try #require(hitView as? ViewportScrollWheelOverlay.ScrollCapturingView)
        let session = try #require(captureView.session)

        let initialCamera = session.editorCamera
        let initialCameraEntityPos = session.mapper.cameraEntity(
            for: initialCamera.cameraFrame(for: session.viewportSize)
        ).position

        // 1. Continuous pixel scroll (trackpad vertical two-finger gesture: deltaX == 0, deltaY == 28) pans target.
        let trackpadScrollCG = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .pixel,
                wheelCount: 2,
                wheel1: 28,
                wheel2: 0,
                wheel3: 0
            )
        )
        let trackpadScrollEvent = try #require(NSEvent(cgEvent: trackpadScrollCG))
        #expect(trackpadScrollEvent.hasPreciseScrollingDeltas)
        captureView.scrollWheel(with: trackpadScrollEvent)

        #expect(session.editorCamera.distance == initialCamera.distance)
        #expect(session.editorCamera.target != initialCamera.target)
        #expect(session.editorCamera.target.y > initialCamera.target.y)

        // 2. Discrete line scroll (mouse wheel) dollies distance.
        let beforeWheelDistance = session.editorCamera.distance
        let beforeWheelTarget = session.editorCamera.target
        let mouseWheelCG = try #require(
            CGEvent(
                scrollWheelEvent2Source: nil,
                units: .line,
                wheelCount: 1,
                wheel1: 5,
                wheel2: 0,
                wheel3: 0
            )
        )
        let mouseWheelEvent = try #require(NSEvent(cgEvent: mouseWheelCG))
        #expect(!mouseWheelEvent.hasPreciseScrollingDeltas)
        captureView.scrollWheel(with: mouseWheelEvent)

        #expect(session.editorCamera.distance < beforeWheelDistance)
        #expect(session.editorCamera.target == beforeWheelTarget)

        // 3. Primary click-drag orbits yaw and pitch.
        let beforeOrbitYaw = session.editorCamera.yaw
        let beforeOrbitPitch = session.editorCamera.pitch
        let downEvent = try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 200, y: 200), flags: [])
        let dragEvent = try makeMouseEvent(type: .leftMouseDragged, location: CGPoint(x: 245, y: 175), flags: [])
        let upEvent = try makeMouseEvent(type: .leftMouseUp, location: CGPoint(x: 245, y: 175), flags: [])
        captureView.mouseDown(with: downEvent)
        captureView.mouseDragged(with: dragEvent)
        captureView.mouseUp(with: upEvent)

        #expect(session.editorCamera.yaw != beforeOrbitYaw)
        #expect(session.editorCamera.pitch != beforeOrbitPitch)

        // 4. Option + click-drag pans target and updates the mapped RealityKit cameraEntity transform.
        let beforeOptionPanTarget = session.editorCamera.target
        let optDown = try makeMouseEvent(type: .leftMouseDown, location: CGPoint(x: 200, y: 200), flags: [.option])
        let optDrag = try makeMouseEvent(type: .leftMouseDragged, location: CGPoint(x: 235, y: 225), flags: [.option])
        let optUp = try makeMouseEvent(type: .leftMouseUp, location: CGPoint(x: 235, y: 225), flags: [])
        captureView.mouseDown(with: optDown)
        captureView.mouseDragged(with: optDrag)
        captureView.mouseUp(with: optUp)

        #expect(session.editorCamera.target != beforeOptionPanTarget)
        let updatedCameraEntityPos = session.mapper.cameraEntity(
            for: session.editorCamera.cameraFrame(for: session.viewportSize)
        ).position
        #expect(updatedCameraEntityPos != initialCameraEntityPos)
    }

    @Test @MainActor func deletingLastShotOrSceneClearsMappedEntitiesFromViewportStage() throws {
        let store = try makeSampleStore()
        let (window, host) = mountViewport(store: store, size: CGSize(width: 640, height: 480))
        defer { closeOffscreenWindow(window) }
        let captureView = try #require(
            host.hitTest(CGPoint(x: 320, y: 240)) as? ViewportScrollWheelOverlay.ScrollCapturingView
        )
        let session = try #require(captureView.session)

        func mapped(in entity: Entity) -> [Entity] {
            (entity.name.hasPrefix("previs:") ? [entity] : []) + entity.children.flatMap(mapped)
        }
        #expect(store.frame != nil)
        #expect(mapped(in: session.mapper.root).count == 4)

        let shotID = try #require(store.currentShot?.id)
        try store.perform(.deleteShot(shotID))
        host.layoutSubtreeIfNeeded()

        #expect(store.currentShot == nil)
        #expect(store.frame == nil)
        #expect(mapped(in: session.mapper.root).isEmpty)
    }

    @Test(.enabled(if: viewportRenderingEnabled && ProcessInfo.processInfo.environment["SHOTS_SNAPSHOT_DIR"] != nil))
    @MainActor
    func writesFullSizeDefaultAndTopSnapshotsWhenSnapshotDirectoryIsSet() async throws {
        let fullDoc = ShotsSamples.twoPersonWalk(small: false)
        let scene = try #require(fullDoc.scenes.first)
        let shot = try #require(scene.shots.first)
        let evaluator = try ShotEvaluator(scene: scene, shotID: shot.id, catalog: ContentCatalog.bundled())
        let frame = evaluator.frame(shot.guideFrames.first ?? 0)
        let look = PrevisLook(scene: scene)
        let renderer = try ShotFrameRenderer()
        let overlayRoot = ViewportGrid.makeOverlayRoot()

        let views = [
            ("d1-sample-default.png", EditorCamera.defaultView),
            ("d1-sample-top.png", EditorCamera(
                target: Vec3(0, 0, -0.8), distance: 10, yaw: 0, pitch: -EditorCamera.maxPitch, focalLength: 24,
                sensor: .super35
            )),
        ]
        for (name, camera) in views {
            let image = try await ViewportSnapshotRenderer.renderSnapshot(
                frame: frame,
                look: look,
                camera: camera,
                overlayRoot: overlayRoot,
                size: frame.canvas.pixelSize,
                renderer: renderer
            )
            let url = try ViewportSnapshotRenderer.writeSnapshot(image: image, named: name)
            #expect(FileManager.default.fileExists(atPath: url.path))
        }
    }
}

@MainActor
private func makeSampleStore() throws -> ShotsStore {
    try ShotsStore(
        catalog: ContentCatalog.bundled(),
        document: ShotsSamples.twoPersonWalk(small: true),
        saveURL: nil
    )
}

@MainActor
private func mountViewport(
    store: ShotsStore,
    size: CGSize,
    appearance: NSAppearance? = NSAppearance(named: .aqua)
) -> (NSWindow, NSHostingView<ShotsViewport>) {
    let host = NSHostingView(rootView: ShotsViewport(store: store))
    host.appearance = appearance
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(
        contentRect: NSRect(origin: .zero, size: size),
        styleMask: [.titled, .closable, .resizable],
        backing: .buffered,
        defer: false
    )
    window.isReleasedWhenClosed = false
    window.appearance = appearance
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    return (window, host)
}

@MainActor
private func closeOffscreenWindow(_ window: NSWindow) {
    window.contentView = nil
    window.delegate = nil
    window.close()
}

private func makeMouseEvent(
    type: NSEvent.EventType,
    location: CGPoint,
    flags: NSEvent.ModifierFlags
) throws -> NSEvent {
    try #require(
        NSEvent.mouseEvent(
            with: type,
            location: location,
            modifierFlags: flags,
            timestamp: ProcessInfo.processInfo.systemUptime,
            windowNumber: 0,
            context: nil,
            eventNumber: 0,
            clickCount: 1,
            pressure: 1.0
        )
    )
}
