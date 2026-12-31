import AppKit
import WebKit

/// The bundled manual in its own window, so a Help control can open it at one heading. A browser drops the
/// heading from the address of a file.
@MainActor
final class ManualWindow: NSObject, WKNavigationDelegate {
    static let shared = ManualWindow()

    private var window: NSWindow?
    private var web: WKWebView?

    /// Put there when the app is assembled. A plain build has none, so Help reads the published copy.
    private let index = Bundle.main.url(forResource: "index", withExtension: "html", subdirectory: "Manual")
    private let published = "https://github.com/RationallyPrime/concept-studio/blob/main/app/docs/manual/Manual.md"

    func show(_ anchor: String? = nil) {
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
        window.contentView = web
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
