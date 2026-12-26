import AppKit
import AVKit
@testable import ConceptStudio
import SwiftUI
import Testing

/// Exercise the actual Edit route, including the opening of the storyboard-only composition and the footer action.
@MainActor
@Suite("Scene Edit layout", .serialized)
struct SceneEditLayoutTests {
    @Test(arguments: [CGSize(width: 980, height: 680), CGSize(width: 1240, height: 820)])
    func editLoadsTheWholeCutIntoOneViewerAndExposesExport(_ size: CGSize) async throws {
        let directory = temporaryTestDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = makeTestSession(preferences: preferences.defaults)
        var project = try ProductionProject.create(at: directory)
        let scene = try project.createScene(named: "Night exterior")
        let shot = try #require(scene.shots.first)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        try project.addToScene(shotID: shot.id, sceneID: scene.id)
        session.production = project
        session.openScene(scene.id, edit: true)
        final class FooterState {
            var title: String?
            var disabled = true
        }
        let footer = FooterState()
        let content = ProductionEditView(session: session)
            .overlayPreferenceValue(ShotPrimaryAction.self) { action in
                Color.clear
                    .onChange(of: action?.title, initial: true) { _, title in footer.title = title }
                    .onChange(of: action?.disabled ?? true, initial: true) { _, disabled in footer.disabled = disabled }
            }
            .frame(width: size.width - StudioSidebar.sceneWidth, height: size.height - 102)
        _ = NSApplication.shared
        let window = NSWindow(
            contentRect: CGRect(origin: .zero, size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: content)
        window.contentView = host
        defer { window.contentView = nil; window.close() }
        // Opening the cut builds its composition off the main actor. In CI's parallel run the main actor is
        // busy enough that this took ~100 s across both sizes before P6 (0.3 s alone), so allow 120 s.
        #expect(await eventually(within: 120) {
            host.layoutSubtreeIfNeeded()
            return !footer.disabled && footer.title == "Export scene"
                && Self.playerView(in: host)?.player?.currentItem != nil
        })
        let viewer = try #require(Self.playerView(in: host))
        let item = try #require(viewer.player?.currentItem)
        let duration = try await item.asset.load(.duration)
        #expect(duration == TakeReviewTiming.shotTime(2 * shot.frameCount))
        let frame = viewer.convert(viewer.bounds, to: host)
        #expect(frame.width >= 260 && frame.height >= 180, "viewer is \(frame.size)")
        // The strip of shots, the last thing that scrolls sideways, is on screen without scrolling the page.
        let page = try #require(Self.scrollViews(in: host).first)
        let strip = try #require(Self.scrollViews(in: page).last)
        let shown = strip.convert(strip.bounds, to: page)
        #expect(page.bounds.contains(shown), "strip is \(shown) in \(page.bounds)")
        #expect(!window.isVisible)
    }

    private static func scrollViews(in view: NSView) -> [NSScrollView] {
        view.subviews.flatMap { [$0 as? NSScrollView].compactMap(\.self) + scrollViews(in: $0) }
    }

    private static func playerView(in view: NSView) -> AVPlayerView? {
        if let player = view as? AVPlayerView { return player }
        return view.subviews.lazy.compactMap { playerView(in: $0) }.first
    }
}
