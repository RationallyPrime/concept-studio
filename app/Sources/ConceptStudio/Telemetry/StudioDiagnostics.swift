import Foundation
import MetricKit

/// Decode just the frame coordinates used for symbolication. Binary names, formatted
/// exception reasons and unknown fields have no representation in the exported tree.
struct DiagnosticStack: Sendable {
    let encoded: String

    init?(_ stack: MXCallStackTree) {
        let bytes = stack.jsonRepresentation()
        let decoder = JSONDecoder()
        // MXCallStackTree returns the tree directly on macOS. Apple's documented JSON
        // representation also shows it enclosed in a "callStackTree" object.
        guard let tree = (try? decoder.decode(Tree.self, from: bytes))
            ?? (try? decoder.decode(Envelope.self, from: bytes))?.callStackTree,
            let data = try? JSONEncoder().encode(tree),
            let json = String(data: data, encoding: .utf8)
        else { return nil }
        encoded = json
    }

    private struct Envelope: Decodable {
        let callStackTree: Tree
    }

    private struct Tree: Codable {
        let callStacks: [Thread]
    }

    private struct Thread: Codable {
        let callStackRootFrames: [Frame]
    }

    private struct Frame: Codable {
        let binaryUUID: UUID?
        let address: UInt64?
        let offsetIntoBinaryTextSegment: UInt64?
        let subFrames: [Frame]?
    }
}

/// The version and build that crashed or hung. MetricKit can deliver a diagnostic after an
/// update, so the reporting process's own version would misattribute it. Only numbers survive.
struct DiagnosticOrigin: Sendable {
    let version: [UInt]
    let build: UInt?

    init(version: String, build: String) {
        self.version = version.split(separator: ".").compactMap { UInt($0) }
        self.build = UInt(build)
    }

    init(_ diagnostic: MXDiagnostic) {
        self.init(version: diagnostic.applicationVersion, build: diagnostic.metaData.applicationBuildVersion)
    }
}

final class StudioDiagnostics: NSObject, MXMetricManagerSubscriber {
    private let since: Date
    private let receive: @MainActor @Sendable (TelemetryEvent) -> Void

    init(since: Date, receive: @escaping @MainActor @Sendable (TelemetryEvent) -> Void) {
        self.since = since
        self.receive = receive
    }

    @MainActor func start() {
        MXMetricManager.shared.add(self)
    }

    @MainActor func stop() {
        MXMetricManager.shared.remove(self)
    }

    /// MetricKit calls on a background queue. Inspect the OS objects and encode the
    /// allowlisted stack here; only sanitized values cross to the sending gate.
    func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            // The whole interval must follow consent. A payload that began earlier is dropped unread.
            guard payload.timeStampBegin >= since, payload.timeStampBegin <= payload.timeStampEnd else { continue }
            let crashes = (payload.crashDiagnostics ?? []).map { crash in
                TelemetryEvent.crash(
                    stack: DiagnosticStack(crash.callStackTree),
                    signal: crash.signal?.intValue,
                    exception: crash.exceptionType?.intValue,
                    origin: DiagnosticOrigin(crash)
                )
            }
            let hangs = (payload.hangDiagnostics ?? []).map { hang in
                TelemetryEvent.hang(stack: DiagnosticStack(hang.callStackTree), origin: DiagnosticOrigin(hang))
            }
            Task { @MainActor [receive] in
                for report in crashes + hangs {
                    receive(report)
                }
            }
        }
    }
}
