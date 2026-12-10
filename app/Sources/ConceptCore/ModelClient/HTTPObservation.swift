import Foundation
import Synchronization

/// One request through `URLSessionTransport`, as the app's developer tracing sees it. Carries no
/// headers and no request body; an error body is kept only for a non-2xx answer.
public struct HTTPExchange: Sendable {
    public let method: String
    public let url: URL?
    public let status: Int?
    public let seconds: Double
    public let streamed: Bool
    public let error: String?
    public let errorBody: Data?
}

/// Off unless the app installs an observer (developer tracing). ConceptCore never reads it itself.
public enum HTTPObservation {
    private static let observer = Mutex<(@Sendable (HTTPExchange) -> Void)?>(nil)
    static let errorBodyLimit = 2048

    public static func install(_ observe: (@Sendable (HTTPExchange) -> Void)?) {
        observer.withLock { $0 = observe }
    }

    public static func report(
        _ request: URLRequest, started: ContinuousClock.Instant, streamed: Bool,
        status: Int? = nil, body: Data? = nil, error: (any Error)? = nil
    ) {
        guard let observe = observer.withLock({ $0 }) else { return }
        let elapsed = started.duration(to: .now)
        let seconds = Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18
        let failed = status.map { !(200 ..< 300).contains($0) } ?? false
        observe(HTTPExchange(
            method: request.httpMethod ?? "GET", url: request.url, status: status, seconds: seconds,
            streamed: streamed, error: error.map { String(describing: $0) },
            errorBody: failed ? body.map { Data($0.prefix(errorBodyLimit)) } : nil
        ))
    }
}
