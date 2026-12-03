import ConceptCore
import SwiftUI
import WebKit

struct TensorBoardView: View {
    let url: URL
    let token: String
    let transport: any HTTPTransport
    @State private var loading = true
    @State private var errorMessage: String?
    @State private var reloadID = UUID()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                if loading {
                    ProgressView("Connecting to TensorBoard…").controlSize(.small)
                } else {
                    Text("Detailed measurements from your cloud GPU.")
                        .font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
                Spacer()
                Button("Reload TensorBoard", systemImage: "arrow.clockwise") {
                    errorMessage = nil
                    loading = true
                    reloadID = UUID()
                }
            }
            if let errorMessage {
                StudioNotice(
                    "TensorBoard could not load. Check that training has started, then reload. \(errorMessage)",
                    symbol: "exclamationmark.triangle"
                )
            }
            TensorBoardWebView(
                url: url,
                token: token,
                transport: transport,
                loading: $loading,
                errorMessage: $errorMessage
            )
            .id(reloadID)
            .id(url)
            .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
            .accessibilityLabel("TensorBoard training charts")
        }
    }
}

private struct TensorBoardWebView: NSViewRepresentable {
    let url: URL
    let token: String
    let transport: any HTTPTransport
    @Binding var loading: Bool
    @Binding var errorMessage: String?

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeNSView(context: Context) -> WKWebView {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        let view = WKWebView(frame: .zero, configuration: config)
        view.navigationDelegate = context.coordinator
        context.coordinator.load(into: view)
        return view
    }

    func updateNSView(_ nsView: WKWebView, context: Context) {}

    static func dismantleNSView(_ nsView: WKWebView, coordinator: Coordinator) {
        coordinator.sessionTask?.cancel()
        nsView.navigationDelegate = nil
        nsView.stopLoading()
    }

    @MainActor final class Coordinator: NSObject, WKNavigationDelegate {
        let parent: TensorBoardWebView

        var sessionTask: Task<Void, Never>?

        init(parent: TensorBoardWebView) {
            self.parent = parent
        }

        /// TensorBoard's page loads scripts, stylesheets and chart data that cannot carry the bearer
        /// header, so the agent trades the bearer for a session cookie scoped to `/tensorboard`.
        /// The cookie goes into this web view's own store before the page loads.
        func load(into view: WKWebView) {
            let url = parent.url
            let token = parent.token
            let transport = parent.transport
            sessionTask = Task { [weak self, weak view] in
                do {
                    let cookie = try await TensorBoardSession.cookie(for: url, token: token, transport: transport)
                    guard let view, !Task.isCancelled else { return }
                    await view.configuration.websiteDataStore.httpCookieStore.setCookie(cookie)
                    guard !Task.isCancelled else { return }
                    view.load(URLRequest(url: url))
                } catch is CancellationError {
                    return
                } catch {
                    self?.fail(error)
                }
            }
        }

        func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
            parent.loading = true
            parent.errorMessage = nil
        }

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            parent.loading = false
        }

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationResponse: WKNavigationResponse
        ) async -> WKNavigationResponsePolicy {
            if navigationResponse.isForMainFrame,
               let response = navigationResponse.response as? HTTPURLResponse,
               response.statusCode >= 400 {
                parent.loading = false
                parent.errorMessage = "The cloud GPU returned an error (\(response.statusCode))."
                return .cancel
            } else {
                return .allow
            }
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) {
            fail(error)
        }

        func webView(
            _ webView: WKWebView,
            didFailProvisionalNavigation navigation: WKNavigation!,
            withError error: any Error
        ) {
            fail(error)
        }

        func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
            parent.loading = false
            parent.errorMessage = "The chart viewer stopped responding."
        }

        private func fail(_ error: any Error) {
            guard (error as NSError).code != NSURLErrorCancelled else { return }
            parent.loading = false
            parent.errorMessage = error.localizedDescription
        }
    }
}

/// The handshake with the pod agent's `POST /tensorboard-session` (pod/agent auth.py).
enum TensorBoardSession {
    /// `tensorBoardURL` is the agent's base URL plus `tensorboard/`; the handshake sits beside it.
    static func sessionURL(for tensorBoardURL: URL) -> URL {
        tensorBoardURL.deletingLastPathComponent().appendingPathComponent("tensorboard-session")
    }

    static func cookie(
        for tensorBoardURL: URL,
        token: String,
        transport: any HTTPTransport
    ) async throws -> HTTPCookie {
        let endpoint = sessionURL(for: tensorBoardURL)
        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response = try await transport.send(request)
        guard (200 ..< 300).contains(response.status) else {
            throw StudioError.message("The cloud GPU refused the TensorBoard sign-in (\(response.status)).")
        }
        return try cookie(from: response.headers["set-cookie"], for: endpoint)
    }

    static func cookie(from header: String?, for endpoint: URL) throws -> HTTPCookie {
        guard let header, let cookie = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": header],
            for: endpoint
        )
        .first(where: {
            $0.name == "podagent_tensorboard" && $0.domain == endpoint.host() && $0.path == "/tensorboard"
        })
        else {
            throw StudioError.message("The cloud GPU sent a TensorBoard sign-in this app could not read.")
        }
        return cookie
    }
}
