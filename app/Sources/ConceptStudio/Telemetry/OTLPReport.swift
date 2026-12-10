import Darwin
import Foundation

/// Only numbers and a known chip family survive persistence of a clean-quit receipt.
struct TelemetryContext: Codable, Sendable {
    private let version: [UInt]
    let build: Int
    private let system: [UInt]
    private let chip: Chip

    private enum Chip: String, Codable, CaseIterable {
        case m1 = "M1", m2 = "M2", m3 = "M3", m4 = "M4", m5 = "M5", m6 = "M6"
        case apple = "Apple silicon", intel = "Intel", other

        static func current() -> Self {
            var bytes = [CChar](repeating: 0, count: 256)
            var size = bytes.count
            guard sysctlbyname("machdep.cpu.brand_string", &bytes, &size, nil, 0) == 0,
                  let brand = String(bytes: bytes.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, encoding: .utf8)
            else { return .other }
            let parts = brand.split(separator: " ")
            if parts.first == "Apple", let family = parts.dropFirst().first {
                return Chip(rawValue: String(family)) ?? .apple
            }
            return brand.contains("Intel") ? .intel : .other
        }
    }

    static let current = Self(bundle: .main)

    init(bundle: Bundle) {
        let os = ProcessInfo.processInfo.operatingSystemVersion
        let buildString = bundle.object(forInfoDictionaryKey: "CFBundleVersion") as? String
        version = StudioVersion.marketing.split(separator: ".").compactMap { UInt($0) }
        build = Int(clamping: UInt(buildString ?? "") ?? 1)
        system = [os.majorVersion, os.minorVersion, os.patchVersion].map { UInt($0) }
        chip = .current()
    }

    func fields(install: UUID?, session: UUID?) -> [TelemetryAttribute] {
        [
            .init("service.name", "app name", .text("concept-studio-app")),
            .init("service.version", "app version", .text(version.map { String($0) }.joined(separator: "."))),
            .init("app.build", "build number", .number(build)),
            .init("os.version", "macOS version", .text(system.map { String($0) }.joined(separator: "."))),
            .init("chip_family", "chip family", .text(chip.rawValue)),
            .init("install_id", "resettable install ID", install.map { .text($0.uuidString) }),
            .init("session_id", "random ID for this launch", session.map { .text($0.uuidString) }),
        ]
    }
}

struct OTLPReport: Sendable {
    let kind: TelemetryKind
    private let attributes: [TelemetryAttribute]
    private let time: String

    init(
        _ event: TelemetryEvent,
        install: UUID,
        session: UUID,
        context: TelemetryContext = .current,
        time: UInt64 = Self.now
    ) {
        kind = event.kind
        attributes = context.fields(install: install, session: session) + event.attributes
        self.time = String(time)
    }

    static var now: UInt64 {
        UInt64(Date().timeIntervalSince1970 * 1_000_000_000)
    }

    func body() throws -> Data {
        func encode(_ selected: [TelemetryAttribute]) -> [[String: Any]] {
            selected.compactMap { field in
                guard let value = field.value else { return nil }
                let encoded: [String: Any] = switch value {
                case let .text(text): ["stringValue": text]
                case let .number(number): ["intValue": String(number)]
                case let .flag(flag): ["boolValue": flag]
                }
                return ["key": field.key, "value": encoded]
            }
        }
        // Logfire reads the service from the OTLP resource; everything else describes the one record.
        let resource: [String: Any] = ["attributes": encode(attributes.filter { $0.key.hasPrefix("service.") })]
        let fields = encode(attributes.filter { !$0.key.hasPrefix("service.") })
        let wire: [String: Any]
        if kind.isDiagnostic {
            // A crash is an error and a hang a warning, so an alert on severity finds them.
            let log: [String: Any] = [
                "timeUnixNano": time,
                "severityNumber": kind == .crash ? 17 : 13,
                "severityText": kind == .crash ? "ERROR" : "WARN",
                "body": ["stringValue": kind.rawValue],
                "attributes": fields,
            ]
            wire = ["resourceLogs": [["resource": resource, "scopeLogs": [["logRecords": [log]]]]]]
        } else {
            let traceID = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            let spanID = UUID().uuidString.replacingOccurrences(of: "-", with: "").suffix(16).lowercased()
            let span: [String: Any] = [
                "name": kind.rawValue,
                "traceId": traceID,
                "spanId": spanID,
                "startTimeUnixNano": time,
                "endTimeUnixNano": time,
                "attributes": fields,
            ]
            wire = ["resourceSpans": [["resource": resource, "scopeSpans": [["spans": [span]]]]]]
        }
        return try JSONSerialization.data(withJSONObject: wire, options: [.sortedKeys, .withoutEscapingSlashes])
    }
}

/// Start immediately. The caller owns the task and can cancel it on opt-out without a waiting queue.
@MainActor
protocol ReportTransport {
    func send(_ body: Data, diagnostic: Bool, completion: @escaping @MainActor @Sendable (Bool) -> Void)
        -> @MainActor () -> Void
}

final class LogfireTransport: ReportTransport {
    private let endpoint: URL
    private let token: String
    private let session: URLSession

    static func configured() -> LogfireTransport? {
        credentials().map { LogfireTransport(endpoint: $0.endpoint, token: $0.token) }
    }

    /// The release build's Logfire endpoint and write token, shared with developer tracing.
    nonisolated static func credentials() -> (endpoint: URL, token: String)? {
        let bundle = Bundle.main
        var endpoint = bundle.object(forInfoDictionaryKey: "ConceptStudioTelemetryEndpoint") as? String
        var token = bundle.object(forInfoDictionaryKey: "ConceptStudioTelemetryToken") as? String
        #if DEBUG
            let env = ProcessInfo.processInfo.environment
            if env["CONCEPTSTUDIO_TELEMETRY_ENDPOINT"] != nil || env["CONCEPTSTUDIO_TELEMETRY_TOKEN"] != nil {
                endpoint = env["CONCEPTSTUDIO_TELEMETRY_ENDPOINT"]
                token = env["CONCEPTSTUDIO_TELEMETRY_TOKEN"]
            }
        #endif
        guard let endpoint, ["https://logfire-us.pydantic.dev", "https://logfire-us.pydantic.dev/"].contains(endpoint),
              let url = URL(string: endpoint), let token, !token.isEmpty,
              !token.contains(where: \.isWhitespace) else { return nil }
        return (url, token)
    }

    init(endpoint: URL, token: String) {
        self.endpoint = endpoint
        self.token = token
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.waitsForConnectivity = false
        config.timeoutIntervalForResource = 5
        session = URLSession(configuration: config)
    }

    func send(_ body: Data, diagnostic: Bool, completion: @escaping @MainActor @Sendable (Bool) -> Void)
        -> @MainActor () -> Void {
        var request = URLRequest(url: endpoint.appending(path: diagnostic ? "v1/logs" : "v1/traces"))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(token, forHTTPHeaderField: "Authorization")
        request.setValue("*", forHTTPHeaderField: "Accept-Language")
        request.setValue("ConceptStudio", forHTTPHeaderField: "User-Agent")
        let task = session.uploadTask(with: request, from: body)
        task.delegate = UploadReceipt(byteCount: body.count, completion: completion)
        task.resume()
        return { task.cancel() }
    }
}

private final class UploadReceipt: NSObject, URLSessionTaskDelegate {
    let byteCount: Int
    let completion: @MainActor @Sendable (Bool) -> Void

    init(byteCount: Int, completion: @escaping @MainActor @Sendable (Bool) -> Void) {
        self.byteCount = byteCount
        self.completion = completion
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError _: (any Error)?) {
        // The receiver can read the entire body and disconnect before replying.
        let sent = task.countOfBytesSent >= byteCount
        Task { @MainActor in completion(sent) }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest _: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}
