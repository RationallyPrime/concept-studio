import ConceptCore
import Foundation

enum TelemetryProjectKind: String { case adapter, production, demo }
enum TelemetryExit: String { case clean, unclean }
enum TelemetryOperation: String { case project, captioning, rental, training, render, sceneExport, studioWork }

enum TelemetryErrorKind: String {
    case studio = "StudioError"
    case network = "URLError"
    case cocoa = "CocoaError"
    case decoding = "DecodingError"
    case configuration = "ConfigurationError"
    case model = "ModelError"
    case hub = "HubError"
    case agent = "AgentStartRefused"
    case rental = "CockpitPodRejection"
    case render = "CockpitPromptRejection"
    case other

    init(_ error: any Error) {
        switch error {
        case is StudioError: self = .studio
        case is URLError: self = .network
        case is CocoaError: self = .cocoa
        case is DecodingError: self = .decoding
        case is ConfigurationError: self = .configuration
        case is ModelError: self = .model
        case is HubError: self = .hub
        case is AgentStartRefused: self = .agent
        case is CockpitPodRejection: self = .rental
        case is CockpitPromptRejection: self = .render
        default: self = .other
        }
    }
}

enum TelemetryValue: Sendable {
    case text(String), number(Int), flag(Bool)
}

struct TelemetryAttribute {
    let key: String
    let label: String
    let value: TelemetryValue?

    init(_ key: String, _ label: String, _ value: TelemetryValue?) {
        self.key = key
        self.label = label
        self.value = value
    }
}

/// The same projection is read with empty values for the disclosure and with typed values for export.
enum TelemetryKind: String, CaseIterable {
    case launch = "App launched"
    case quit = "App quit"
    case project = "Project opened"
    case step = "Training step reached"
    case captions = "Captioning run"
    case rentalStart = "Rental started"
    case rentalEnd = "Rental ended"
    case trainingEnd = "Training run ended"
    case renderSubmit = "Render submitted"
    case renderEnd = "Render ended"
    case sceneExport = "Scene exported"
    case update = "Update installed"
    case failure = "Operation failed"
    case crash = "Crash diagnostic"
    case hang = "Hang diagnostic"

    var isDiagnostic: Bool {
        self == .crash || self == .hang
    }

    fileprivate func attributes(_ v: TelemetryValues) -> [TelemetryAttribute] {
        let model = TelemetryAttribute("base_model", "built-in base model", v.model.map { .text($0.value) })
        let outcome = TelemetryAttribute("outcome", "outcome", v.outcome.map { .text($0.rawValue) })
        let route = TelemetryAttribute("route", "render route", v.route.map { .text($0.rawValue) })
        let minutes = TelemetryAttribute("minutes_bucket", "elapsed minutes (range)", v.seconds.map {
            .text(Self.range($0 / 60, cuts: [1, 5, 15, 30, 60, 120]))
        })
        switch self {
        case .launch:
            return [.init("previous_exit", "previous exit, when known", v.previous.map { .text($0.rawValue) })]
        case .quit:
            return [.init("session_seconds", "session length in seconds", v.sessionSeconds.map { .number($0) })]
        case .project:
            return [.init("project_kind", "kind of project", v.project.map { .text($0.rawValue) })]
        case .step:
            return [.init("step", "step reached", v.step.map { .text($0.title) }), model]
        case .captions:
            return [
                .init("provider", "provider prefix", v.provider.map { .text($0.rawValue + ":") }),
                .init("image_count_bucket", "image count (range)", v.images.map {
                    .text(Self.range(Double($0), cuts: [1, 2, 10, 50, 100, 500]))
                }),
                .init("written", "number written", v.written.map { .number($0) }),
                .init("failed", "number failed", v.failed.map { .number($0) }),
                .init("critic", "critic on or off", v.critic.map { .flag($0) }),
            ]
        case .rentalStart, .rentalEnd:
            var fields: [TelemetryAttribute] = [
                .init("gpu_type", "GPU family", v.gpu.map { .text($0.rawValue) }),
                .init("cloud", "Secure or Community cloud, when known", v.cloud.map { .text($0.rawValue) }),
                .init("image", "kind of pod image", v.image.map { .text($0.rawValue) }),
            ]
            if self == .rentalEnd {
                fields.append(.init("end_reason", "end reason, when known", v.reason.map { .text($0.rawValue) }))
                fields.append(minutes)
            }
            return fields
        case .trainingEnd: return [model, outcome, minutes]
        case .renderSubmit: return [route]
        case .renderEnd:
            return [route, outcome, .init("seconds_bucket", "elapsed seconds (range)", v.seconds.map {
                .text(Self.range($0, cuts: [1, 10, 30, 60, 300, 900]))
            })]
        case .sceneExport: return [outcome]
        case .update:
            return [
                .init("from_build", "previous build number", v.fromBuild.map { .number($0) }),
                .init("to_build", "installed build number", v.toBuild.map { .number($0) }),
            ]
        case .failure:
            return [
                .init("operation", "kind of operation", v.operation.map { .text($0.rawValue) }),
                .init("error_type", "error type", v.error.map { .text($0.rawValue) }),
            ]
        case .crash, .hang:
            let stack = TelemetryAttribute(
                "call_stack_tree",
                "stack frame addresses, binary IDs and offsets",
                v.stack.map { .text($0.encoded) }
            )
            let origin: [TelemetryAttribute] = [
                .init("origin_version", "app version that crashed or hung", v.origin.flatMap { origin in
                    origin.version.isEmpty ? nil : .text(origin.version.map { String($0) }.joined(separator: "."))
                }),
                .init("origin_build", "build number that crashed or hung", v.origin?.build.map {
                    .number(Int(clamping: $0))
                }),
            ]
            if self == .hang { return origin + [stack] }
            return origin + [
                .init("signal", "signal number", v.signal.map { .number($0) }),
                .init("exception_type", "exception type number", v.exception.map { .number($0) }),
                stack,
            ]
        }
    }

    private static func range(_ value: Double, cuts: [Int]) -> String {
        var lower = 0
        for upper in cuts {
            if value < Double(upper) { return lower == upper - 1 ? String(lower) : "\(lower)-\(upper - 1)" }
            lower = upper
        }
        return "\(lower)+"
    }
}

private struct TelemetryValues {
    var fromBuild: Int?
    var toBuild: Int?
    var sessionSeconds: Int?
    var previous: TelemetryExit?
    var seconds: TimeInterval?
    var project: TelemetryProjectKind?
    var step: StudioStep?
    var model: TelemetryModel?
    var provider: Provider?
    var images: Int?
    var written: Int?
    var failed: Int?
    var critic: Bool?
    var gpu: TelemetryGPU?
    var cloud: GPUCloud?
    var image: TelemetryImage?
    var reason: TelemetryEndReason?
    var outcome: TelemetryOutcome?
    var route: TelemetryRoute?
    var operation: TelemetryOperation?
    var error: TelemetryErrorKind?
    var stack: DiagnosticStack?
    var signal: Int?
    var exception: Int?
    var origin: DiagnosticOrigin?
}

struct TelemetryEvent {
    let kind: TelemetryKind
    private let values: TelemetryValues
    var attributes: [TelemetryAttribute] {
        kind.attributes(values)
    }

    private init(_ kind: TelemetryKind, _ values: TelemetryValues) {
        self.kind = kind
        self.values = values
    }

    static func launch(_ previous: TelemetryExit?) -> Self {
        Self(.launch, .init(previous: previous))
    }

    static func quit(seconds: Int) -> Self {
        Self(.quit, .init(sessionSeconds: seconds))
    }

    static func updateInstalled(from: Int, to: Int) -> Self {
        Self(.update, .init(fromBuild: from, toBuild: to))
    }

    static func projectOpened(_ kind: TelemetryProjectKind) -> Self {
        Self(.project, .init(project: kind))
    }

    static func trainingStep(_ step: StudioStep, model: TelemetryModel?) -> Self {
        Self(.step, .init(step: step, model: model))
    }

    static func captioningRun(provider: Provider?, images: Int, written: Int, failed: Int, critic: Bool) -> Self {
        Self(.captions, .init(provider: provider, images: images, written: written, failed: failed, critic: critic))
    }

    static func rentalStarted(gpu: TelemetryGPU, cloud: GPUCloud?, image: TelemetryImage) -> Self {
        Self(.rentalStart, .init(gpu: gpu, cloud: cloud, image: image))
    }

    static func rentalEnded(
        gpu: TelemetryGPU,
        cloud: GPUCloud?,
        image: TelemetryImage,
        reason: TelemetryEndReason?,
        seconds: TimeInterval?
    ) -> Self {
        Self(.rentalEnd, .init(seconds: seconds, gpu: gpu, cloud: cloud, image: image, reason: reason))
    }

    static func trainingRunEnded(model: TelemetryModel?, outcome: TelemetryOutcome, seconds: TimeInterval?) -> Self {
        Self(.trainingEnd, .init(seconds: seconds, model: model, outcome: outcome))
    }

    static func renderSubmitted(route: TelemetryRoute) -> Self {
        Self(.renderSubmit, .init(route: route))
    }

    static func renderEnded(route: TelemetryRoute, outcome: TelemetryOutcome, seconds: TimeInterval?) -> Self {
        Self(.renderEnd, .init(seconds: seconds, outcome: outcome, route: route))
    }

    static func sceneExported(outcome: TelemetryOutcome) -> Self {
        Self(.sceneExport, .init(outcome: outcome))
    }

    static func operationFailed(operation: TelemetryOperation, error: TelemetryErrorKind) -> Self {
        Self(.failure, .init(operation: operation, error: error))
    }

    static func crash(stack: DiagnosticStack?, signal: Int?, exception: Int?, origin: DiagnosticOrigin?) -> Self {
        Self(.crash, .init(stack: stack, signal: signal, exception: exception, origin: origin))
    }

    static func hang(stack: DiagnosticStack?, origin: DiagnosticOrigin?) -> Self {
        Self(.hang, .init(stack: stack, origin: origin))
    }
}

enum TelemetryDisclosure {
    static var sent: [(title: String, fields: String)] {
        [("Every report", (TelemetryContext.current.fields(install: nil, session: nil).map(\.label)
                + ["event time", "random trace and span IDs for usage events"]).joined(separator: ", "))] +
            TelemetryKind.allCases.map { kind in
                (kind.rawValue, kind.attributes(.init()).map(\.label).joined(separator: ", "))
            }
    }

    static let neverSent = "File or folder paths, project, scene, shot or adapter names, triggers, captions, prompts, "
        + "pictures, clips, error messages, account names, API keys, pod IDs or Hugging Face repository names."
}
