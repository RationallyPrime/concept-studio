import SwiftUI
import WebKit

struct TensorBoardView: View {
    let url: URL
    let token: String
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
            TensorBoardWebView(url: url, token: token, loading: $loading, errorMessage: $errorMessage)
                .id(reloadID)
                .frame(maxWidth: .infinity, minHeight: 240, maxHeight: .infinity)
                .accessibilityLabel("TensorBoard training charts")
        }
    }
}

private struct TensorBoardWebView: NSViewRepresentable {
    let url: URL
    let token: String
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
            sessionTask = Task { [weak self, weak view] in
                do {
                    let cookie = try await TensorBoardSession.cookie(for: url, token: token)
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

    static func cookie(for tensorBoardURL: URL, token: String, session: URLSession = .shared) async throws
        -> HTTPCookie {
        var request = URLRequest(url: sessionURL(for: tensorBoardURL), timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (data, response) = try await session.data(for: request)
        if let http = response as? HTTPURLResponse, !(200 ..< 300).contains(http.statusCode) {
            throw StudioError.message("The cloud GPU refused the TensorBoard sign-in (\(http.statusCode)).")
        }
        return try cookie(from: data, for: tensorBoardURL)
    }

    static func cookie(from data: Data, for tensorBoardURL: URL, now: Date = Date()) throws -> HTTPCookie {
        let reply = try JSONDecoder().decode(TensorBoardSessionReply.self, from: data)
        var properties: [HTTPCookiePropertyKey: Any] = [
            .name: reply.cookie,
            .value: reply.value,
            .domain: tensorBoardURL.host() ?? "",
            .path: reply.path,
            .expires: now.addingTimeInterval(TimeInterval(reply.maxAgeS)),
        ]
        if reply.secure { properties[.secure] = "TRUE" }
        guard let cookie = HTTPCookie(properties: properties) else {
            throw StudioError.message("The cloud GPU sent a TensorBoard sign-in this app could not read.")
        }
        return cookie
    }
}

struct TensorBoardSessionReply: Decodable {
    let cookie: String
    let value: String
    let path: String
    let maxAgeS: Int
    let secure: Bool

    enum CodingKeys: String, CodingKey {
        case cookie, value, path, secure
        case maxAgeS = "max_age_s"
    }
}
