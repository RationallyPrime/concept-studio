import ConceptCore
import Foundation

/// Where a failure's text came from. It decides what Studio can honestly say about money.
enum FailureSource: Equatable {
    /// Raised by Studio, or answered by a service while Studio asked.
    case studio
    /// Reported by a render worker or a queued job.
    case worker
    /// How a training run on a rented GPU ended.
    case training
}

/// What Studio knows about money. No case is a guess: without knowledge there is no sentence, or `unsure`.
enum FailureCharge: Equatable {
    case notSent, refused, noGPU, answered, workerTime, rental, stillBilling, mayHaveBeen, unsure
    /// The cost of the worker time a job used, from its own run time.
    case ran(Double)

    var sentence: String {
        switch self {
        case .notSent: "Nothing was sent, so nothing was charged."
        case .refused: "The request was refused, so it was not charged."
        case .noGPU: "No GPU was started, so this try cost no GPU time."
        case .answered: "The model did answer, so this still counts toward your usage."
        case .workerTime: "RunPod charges for the time its worker ran, even when the job fails."
        case .rental: "A rented GPU is billed for as long as it runs, whether the run succeeds or not."
        case .stillBilling: "It may still be billing."
        case .mayHaveBeen: "It may have been charged. Check your billing."
        case .unsure: "Studio can’t tell whether this was charged."
        case let .ran(cost):
            "This attempt used about \(StudioMoney.format(cost)) of GPU time. RunPod’s bill has the exact figure."
        }
    }
}

enum FailureFix: Equatable {
    case settings(SettingsAnchor)
    case compute
    case link(String, URL)

    var title: String {
        switch self {
        case .settings: "Open Settings"
        case .compute: "Open Compute"
        case let .link(title, _): title
        }
    }
}

/// A failure in plain words: what happened, what it cost when that is known, and what to do next.
struct FailureExplanation: Equatable, Identifiable {
    let what: String
    let charge: FailureCharge?
    let next: String
    let fix: FailureFix?
    /// The original text, for a problem report.
    let details: String
    var isUnknown = false

    var id: String {
        details
    }

    var sentences: String {
        [what, charge?.sentence, next].compactMap(\.self).filter { !$0.isEmpty }.joined(separator: " ")
    }

    /// Text that only a service, a system framework or a crashed script writes. Studio's own messages are
    /// sentences and match none of these.
    private static let raw = "HTTP \\d{3}|^(transport|malformed|unsupported): |Error Domain|ErrorDomain"
        + "|\\(error -?\\d+\\.?\\)|^The operation couldn|Traceback \\(|\\b\\w*(Error|Exception): |^\\s*[{<\\[]"
        + "|RunPod \\(\\d{3}\\)|Runpod serverless: "

    /// Nil when the text is one of Studio's own plain sentences, which is shown as written.
    /// `cost` is the job's measured worker cost, when there is one.
    static func of(_ text: String, from source: FailureSource = .studio, cost: Double? = nil) -> Self? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }
        let ran = source == .worker ? cost.flatMap { $0 > 0 ? FailureCharge.ran($0) : nil } : nil
        if let (rule, captured) = FailureRule.first(for: text, from: source) {
            let placed: FailureCharge? = rule.billedByPlace ? Self.charge(at: source) : nil
            // What a job has used so far doesn't replace the warning that it is still running up a bill.
            let charge = rule.charge == .stillBilling ? rule.charge : ran ?? rule.charge ?? placed
            if rule.keepsText {
                // Studio's own sentence already says what happened. It only gains a button or a cost.
                let fix = rule.fix(captured)
                guard fix != nil || charge != nil || source != .studio else { return nil }
                return Self(what: text, charge: charge, next: rule.next, fix: fix, details: text)
            }
            return Self(
                what: rule.what.isEmpty ? captured ?? text : rule.what, charge: charge, next: rule.next,
                fix: rule.fix(captured), details: text,
                isUnknown: rule.isUnknown
            )
        }
        guard source != .studio || text.range(of: raw, options: .regularExpression) != nil else { return nil }
        let what = switch source {
        case .studio: "Something failed, and Studio doesn’t know what it was."
        case .worker: "The job failed, and Studio doesn’t know why."
        case .training: "Training ended without a trained model, and Studio doesn’t know why."
        }
        return Self(
            what: what, charge: ran ?? (source == .worker ? .unsure : charge(at: source)),
            next: "Try again. If it happens again, report it and include the details.",
            fix: source == .training ? .compute : nil, details: text, isUnknown: true
        )
    }

    /// The plain sentences for a place with no room for a button. The original stays where it already is.
    static func summary(_ text: String, from source: FailureSource = .studio) -> String {
        of(text, from: source)?.sentences ?? text
    }

    private static func charge(at source: FailureSource) -> FailureCharge? {
        switch source {
        case .studio: nil
        case .worker: .workerTime
        case .training: .rental
        }
    }
}

extension StudioSession {
    /// Errors that don't name their service say it here, so the explanation can.
    static func describe(_ error: any Error) -> String {
        if !OutsideEdit.isOutside, let conflict = error as? FilmConflict { return conflict.plainMessage }
        if let error = error as? HubError {
            switch error {
            case .http, .transport: return "Hugging Face: " + error.localizedDescription
            case .conflict, .malformed, .unsupported: break
            }
        }
        if case let .http(status, _) = error as? ModelError, ![401, 403].contains(status) {
            return "Model service: " + error.localizedDescription
        }
        return error.localizedDescription
    }
}
