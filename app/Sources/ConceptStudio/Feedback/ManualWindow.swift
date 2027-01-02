import AppKit
import SwiftUI
import WebKit

/// The bundled manual in its own window, so a Help control can open it at one heading. A browser drops the
/// heading from the address of a file.
@MainActor
final class ManualWindow: NSObject, WKNavigationDelegate {
    static let shared = ManualWindow()

    private var window: NSWindow?
    private var web: WKWebView?
    private let place = ManualPlace()

    /// Put there when the app is assembled. A plain build has none, so Help reads the published copy.
    private let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Manual")
    private let published = "https://github.com/RationallyPrime/concept-studio/blob/main/app/docs/manual/Manual.md"

    func show(_ anchor: String? = nil) {
        place.screen = anchor ?? StudioNavigator.shared.session?.screenHelp.anchor ?? ""
        open(anchor)
    }

    private func open(_ anchor: String?) {
        let fragment = anchor.map { "#" + $0 } ?? ""
        guard let index else {
            URL(string: published + fragment).map { _ = NSWorkspace.shared.open($0) }
            return
        }
        let web = web ?? makeWindow()
        guard let page = URL(string: index.absoluteString + fragment) else { return }
        web.loadFileURL(page, allowingReadAccessTo: index.deletingLastPathComponent())
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    private func makeWindow() -> WKWebView {
        let web = WKWebView(frame: NSRect(x: 0, y: 0, width: 820, height: 760))
        web.navigationDelegate = self
        web.allowsBackForwardNavigationGestures = true
        let window = NSWindow(
            contentRect: web.frame, styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "User manual"
        let content = NSHostingController(rootView: ManualContent(place: place, web: web) { [weak self] anchor in
            self?.open(anchor)
        })
        content.sizingOptions = []
        window.contentViewController = content
        window.setContentSize(web.frame.size)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("ConceptStudioManual")
        (self.window, self.web) = (window, web)
        return web
    }

    func webView(_: WKWebView, decidePolicyFor action: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard let url = action.request.url else { return .cancel }
        if url.isFileURL, url.path == index?.path { return .allow }
        // Web pages open in the browser and pictures with the Mac.
        if url.isFileURL, url.pathExtension == "zip" {
            saveCopy(of: url)
        } else {
            NSWorkspace.shared.open(url)
        }
        return .cancel
    }

    /// The practice project is inside the app, which must not be changed, so it is copied out.
    private func saveCopy(of file: URL) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }
            try FileManager.default.copyItem(at: file, to: destination)
        } catch {
            NSAlert(error: error).runModal()
        }
    }
}

/// The question bar over the manual's pages.
private struct ManualContent: View {
    let place: ManualPlace
    let web: WKWebView
    let read: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ManualAskBar(place: place, read: read)
            Divider()
            ManualPages(web: web)
        }
    }
}

private struct ManualPages: NSViewRepresentable {
    let web: WKWebView

    func makeNSView(context _: Context) -> WKWebView {
        web
    }

    func updateNSView(_: WKWebView, context _: Context) {}
}
