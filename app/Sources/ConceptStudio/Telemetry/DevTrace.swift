import ConceptCore
import CryptoKit
import Foundation
import Synchronization

/// Developer tracing: full-detail records (HTTP calls, pod guard heartbeats, rental decisions, error
/// text) sent to the release build's Logfire project. Off unless turned on for this Mac with
///
///     defaults write ~/Library/Containers/is.conceptstudio.app/Data/Library/Preferences/is.conceptstudio.app \
///         ConceptStudio.devTracing -bool true
///
/// (the app is sandboxed, so its defaults live in its container) or `CONCEPTSTUDIO_DEV_TRACING=1` in the
/// environment of a launch from Terminal; read once at launch. It is separate from the
/// tester telemetry and its consent switch: nothing here is on by default or shown in the disclosure.
/// Strings are scrubbed of credentials before they leave the Mac.
final class DevTrace: Sendable {
    static let flagKey = "ConceptStudio.devTracing"
    static let shared = DevTrace.configured()

    enum Level: Int, Sendable {
        case debug = 5, info = 9, warn = 13, error = 17
    }

    enum Value: Sendable {
        case text(String), int(Int), double(Double), bool(Bool)
    }

    private let endpoint: URL?
    private let token: String?
    private let session: URLSession
    private let launch = UUID().uuidString
    private let signatures = Mutex<[String: String]>([:])

    var enabled: Bool {
        endpoint != nil
    }

    private init(endpoint: URL?, token: String?) {
        self.endpoint = endpoint
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 10
        session = URLSession(configuration: config)
    }

    static func configured(
        environment: [String: String] = ProcessInfo.processInfo.environment, defaults: UserDefaults = .standard
    ) -> DevTrace {
        let on = environment["CONCEPTSTUDIO_DEV_TRACING"] == "1" || defaults.bool(forKey: flagKey)
        guard on, let credentials = LogfireTransport.credentials() else { return DevTrace(endpoint: nil, token: nil) }
        return DevTrace(endpoint: credentials.endpoint, token: credentials.token)
    }

    /// Installs the HTTP observer and records that tracing is on. Call once at launch.
    func start() {
        guard enabled else { return }
        HTTPObservation.install { [self] exchange in record(exchange) }
        event("Dev tracing on", ["app.build": Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String])
    }

    // MARK: - Recording

    /// One record. `trace` groups records into one Logfire trace (a pod ID, a take ID); without it
    /// records group by launch.
    func event(_ name: String, trace: String? = nil, level: Level = .info, _ attributes: [String: Any?] = [:]) {
        guard enabled else { return }
        let fields = attributes.compactMap { key, value in Self.value(value).map { (key, Self.scrub(key: key, $0)) } }
        let time = UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
        send(name: name, trace: trace ?? launch, level: level, fields: fields, start: time, end: time)
    }

    /// Whether `signature` differs from the last one recorded under `key`, for records sent only on change.
    func changed(_ key: String, _ signature: String) -> Bool {
        signatures.withLock { last in
            defer { last[key] = signature }
            return last[key] != signature
        }
    }

    /// The full error text behind a tester telemetry `Operation failed`.
    func failure(_ operation: String, _ error: any Error, trace: String? = nil) {
        guard enabled else { return }
        event("Failed: \(operation)", trace: trace, level: .error, [
            "operation": operation,
            "error.type": String(reflecting: type(of: error)),
            "error.message": error.localizedDescription,
            "error.detail": String(describing: error),
        ])
    }

    private func record(_ exchange: HTTPExchange) {
        let url = exchange.url
        let failed = exchange.error != nil || (exchange.status.map { $0 >= 400 } ?? false)
        event(
            "HTTP \(exchange.method) \(url?.host() ?? "?")\(url?.path() ?? "")",
            trace: Self.podID(in: url),
            level: failed ? .warn : .debug,
            [
                "http.method": exchange.method,
                "http.host": url?.host(),
                "http.path": url?.path(),
                "http.query": url.flatMap(Self.queryNames),
                "http.status": exchange.status,
                "http.streamed": exchange.streamed,
                "duration_ms": Int(exchange.seconds * 1000),
                "error.detail": exchange.error,
                "http.error_body": exchange.errorBody.flatMap { String(bytes: $0, encoding: .utf8) },
            ]
        )
    }

    // MARK: - Wire

    private func send(
        name: String,
        trace: String,
        level: Level,
        fields: [(String, Value)],
        start: UInt64,
        end: UInt64
    ) {
        guard let endpoint, let token else { return }
        func encode(_ value: Value) -> [String: Any] {
            switch value {
            case let .text(text): ["stringValue": text]
            case let .int(number): ["intValue": String(number)]
            case let .double(number): ["doubleValue": number]
            case let .bool(flag): ["boolValue": flag]
            }
        }
        var attributes = fields.map { ["key": $0.0, "value": encode($0.1)] as [String: Any] }
        attributes.append(["key": "logfire.level_num", "value": encode(.int(level.rawValue))])
        attributes.append(["key": "logfire.msg", "value": encode(.text(Self.scrub(name)))])
        attributes.append(["key": "dev_trace", "value": encode(.bool(true))])
        var span: [String: Any] = [
            "name": Self.scrub(name),
            "traceId": Self.hex(SHA256.hash(data: Data("trace:\(trace)".utf8)), bytes: 16),
            "spanId": Self.hex(SHA256.hash(data: Data(UUID().uuidString.utf8)), bytes: 8),
            "startTimeUnixNano": String(start),
            "endTimeUnixNano": String(end),
            "attributes": attributes,
        ]
        if level == .error { span["status"] = ["code": 2] }
        let resource: [String: Any] = ["attributes": [
            ["key": "service.name", "value": encode(.text("concept-studio-app"))],
            ["key": "service.version", "value": encode(.text(StudioVersion.marketing))],
        ]]
        let wire: [String: Any] = ["resourceSpans": [["resource": resource, "scopeSpans": [["spans": [span]]]]]]
        guard let body = try? JSONSerialization.data(withJSONObject: wire, options: [.withoutEscapingSlashes])
        else { return }
        var request = URLRequest(url: endpoint.appending(path: "v1/traces"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        // A plain data task: URLSessionTransport would observe this request and trace its own traces.
        session.uploadTask(with: request, from: body).resume()
    }

    // MARK: - Helpers

    private static func value(_ any: Any?) -> Value? {
        switch any {
        case nil: nil
        case let value as Value: value
        case let value as Bool: .bool(value)
        case let value as Int: .int(value)
        case let value as Int64: .int(Int(value))
        case let value as Double where value.isFinite: .double(value)
        case let value as Double: .text(String(value))
        case let value as String: .text(value)
        case let value as Date: .text(value.ISO8601Format())
        case let value as UUID: .text(value.uuidString)
        case let value?: .text(String(describing: value))
        }
    }

    private static let secretKeys = ["token", "secret", "password", "apikey", "api_key", "authorization", "credential"]
    private static let secretPatterns = [
        #"rpa_[A-Za-z0-9]{8,}"#, #"hf_[A-Za-z0-9]{8,}"#, #"sk-[A-Za-z0-9_\-]{8,}"#, #"pylf_v\d+_[A-Za-z0-9_]+"#,
        #"AIza[0-9A-Za-z_\-]{20,}"#, #"(?i)bearer\s+[A-Za-z0-9._\-]+"#, #"(?i)(token|key|secret)=[^&\s"]+"#,
    ]

    private static func scrub(key: String, _ value: Value) -> Value {
        if secretKeys.contains(where: { key.lowercased().contains($0) }) { return .text("[redacted]") }
        if case let .text(text) = value { return .text(scrub(text)) }
        return value
    }

    static let textLimit = 4096

    static func scrub(_ text: String) -> String {
        String(withoutSecrets(text).prefix(textLimit))
    }

    static func withoutSecrets(_ text: String) -> String {
        var clean = text
        for pattern in secretPatterns {
            clean = clean.replacingOccurrences(of: pattern, with: "[redacted]", options: .regularExpression)
        }
        return clean
    }

    /// Query parameter names only; their values may hold anything.
    private static func queryNames(_ url: URL) -> String? {
        let names = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.map(\.name) ?? []
        return names.isEmpty ? nil : names.joined(separator: ",")
    }

    /// RunPod REST paths (`/v2/pods/<id>/...`) and pod proxy hosts (`<id>-8188.proxy.runpod.net`) name a pod.
    private static func podID(in url: URL?) -> String? {
        guard let url else { return nil }
        if let host = url.host(), host.hasSuffix(".proxy.runpod.net") {
            return host.split(separator: "-").first.map(String.init)
        }
        let parts = url.pathComponents
        if let index = parts.firstIndex(of: "pods"), parts.indices.contains(index + 1) { return parts[index + 1] }
        return nil
    }

    private static func hex(_ digest: SHA256.Digest, bytes: Int) -> String {
        digest.prefix(bytes).map { String(format: "%02x", $0) }.joined()
    }
}
