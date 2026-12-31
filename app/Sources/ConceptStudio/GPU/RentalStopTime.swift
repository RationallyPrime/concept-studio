import ConceptCore
import Foundation

/// How long a rented GPU still has to run. Every rental carries a stop time that RunPod keeps by itself, so it
/// ends with Studio closed or the Mac asleep. Studio's existing pod checks move that time while they run.
enum RentalNeed: Equatable {
    /// A training run: the time it needs with room to spare. `measured` once its real speed is known.
    case training(TimeInterval, measured: Bool)
    /// Work Studio itself drives: waiting, uploads, captioning and saving results. It ends when Studio does.
    case attended
    /// Pictures and clips the GPU finishes on its own after Studio has sent them.
    case rendering
    /// "Keep running while idle": only the spending limit ends the rental.
    case untilSpendingLimit

    var seconds: TimeInterval {
        switch self {
        case let .training(seconds, _): seconds
        case .attended: 2 * 3600
        case .rendering: 4 * 3600
        case .untilSpendingLimit: .infinity
        }
    }
}

/// The arithmetic of a stop time. It is never later than the moment the spending limit runs out.
struct RentalStopTime: Equatable {
    /// RunPod refuses a time that has passed, and money that is all but spent still needs a valid one.
    static let shortest: TimeInterval = 120
    /// Smaller moves are not worth a request.
    static let laterStep: TimeInterval = 600
    static let earlierStep: TimeInterval = 3600
    /// Money is kept to closely: this only leaves out rounding.
    static let spendingStep: TimeInterval = 120

    let date: Date
    /// The most the GPU can cost from now until `date`.
    let mostUSD: Double
    /// The spending limit ends the rental before the work's own time does.
    let endsAtSpendingLimit: Bool

    init(need: RentalNeed, now: Date, spendingLeft: Double, hourlyRate: Double) {
        let affordable = hourlyRate > 0 ? max(0, spendingLeft) / hourlyRate * 3600 : .infinity
        // With neither a price nor an end, a day is the longest a rental goes unchecked.
        let length = min(need.seconds, affordable)
        let seconds = max(Self.shortest, length.isFinite ? length : 24 * 3600)
        date = now.addingTimeInterval(seconds)
        mostUSD = min(max(0, spendingLeft), seconds / 3600 * max(0, hourlyRate))
        endsAtSpendingLimit = affordable < need.seconds
    }

    /// The time to ask RunPod for, or nil to leave the current one. A time moves later when the work needs it. It
    /// moves earlier when the money ends first, as with a run that has a smaller limit of its own, and for a
    /// training run whose real speed is known. Otherwise a waiting GPU keeps what was agreed.
    func change(from current: Date?, need: RentalNeed) -> Date? {
        guard let current else { return date }
        if date.timeIntervalSince(current) >= Self.laterStep { return date }
        if endsAtSpendingLimit, current.timeIntervalSince(date) >= Self.spendingStep { return date }
        if case .training(_, measured: true) = need, current.timeIntervalSince(date) >= Self.earlierStep {
            return date
        }
        return nil
    }
}

/// RunPod's times are RFC 3339, with or without fractional seconds.
enum RunPodTime {
    static func date(_ text: String?) -> Date? {
        text.flatMap {
            (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse($0))
                ?? (try? Date.ISO8601FormatStyle().parse($0))
        }
    }

    static func text(_ date: Date) -> String {
        date.formatted(.iso8601)
    }

    /// A clock time, with the day when it isn't today.
    static func clock(_ date: Date, now: Date = Date()) -> String {
        Calendar.current.isDate(date, inSameDayAs: now) ? date.formatted(date: .omitted, time: .shortened)
            : date.formatted(.dateTime.weekday(.wide).hour().minute())
    }
}

extension RentedPod {
    var stopDate: Date? {
        RunPodTime.date(stopAt)
    }
}

extension GPUProvider {
    /// Sets the stop time and checks that RunPod's answer carries it: an accepted request alone proves nothing.
    func confirmStopTime(id: String, at date: Date) async throws -> RentedPod {
        let updated = try await setStopTime(id: id, at: date)
        guard updated.id == id, let confirmed = updated.stopDate, abs(confirmed.timeIntervalSince(date)) < 60 else {
            throw StudioError.message("RunPod did not confirm a stop time for this GPU.")
        }
        return updated
    }
}

/// What came of the last request, so a refusal is shown and isn't repeated every few seconds.
struct StopTimeAttempt {
    static let retryInterval: TimeInterval = 60
    private(set) var problem: String?
    private var retryAt = Date.distantPast

    func mayAsk(at now: Date) -> Bool {
        now >= retryAt
    }

    mutating func succeeded() {
        self = StopTimeAttempt()
    }

    mutating func failed(_ error: any Error, stop: Date?, at now: Date) {
        retryAt = now.addingTimeInterval(Self.retryInterval)
        problem = (stop.map { "RunPod still stops this GPU at \(RunPodTime.clock($0, now: now)), "
                + "but Studio could not move that time. "
        }
            ?? "This GPU has no stop time at RunPod yet. Keep Studio open and this Mac awake. ")
            + "Studio tries again every minute. " + error.localizedDescription
    }
}
