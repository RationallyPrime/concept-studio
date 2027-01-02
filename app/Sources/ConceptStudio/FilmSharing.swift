import AppKit
import ConceptCore
import Foundation
import Observation

/// Whether each film may be sent to AI labs. The answer is kept on this Mac and never in the film's folder, so a film
/// handed to someone else asks them.
@MainActor @Observable
final class FilmSharing {
    private static let key = "filmsSentToLabs"

    /// Nobody can be asked until the window provides this. Until then nothing is sent.
    @ObservationIgnored var present: (@MainActor (FilmLabQuestion) async -> Bool)?
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var asking: [UUID: Task<Bool, Never>] = [:]
    @ObservationIgnored private var lastAnswered: ContinuousClock.Instant?
    private var answers: [String: Bool]

    init(preferences: UserDefaults) {
        self.preferences = preferences
        answers = preferences.dictionary(forKey: Self.key) as? [String: Bool] ?? [:]
    }

    /// Nil until the question has been answered for the film. Setting nil makes Studio ask again.
    subscript(film: UUID) -> Bool? {
        get { answers[film.uuidString] }
        set {
            answers[film.uuidString] = newValue
            preferences.set(answers, forKey: Self.key)
        }
    }

    /// Returns when the film may be sent, asking first if nobody has answered yet. Requests that arrive while the
    /// question is showing wait for the same answer.
    func require(_ film: UUID, question: @autoclosure () -> FilmLabQuestion) async throws {
        if self[film] == nil {
            guard let present else { throw FilmNotSent.nobodyToAsk }
            let task: Task<Bool, Never>
            if let open = asking[film] { task = open } else {
                let question = question()
                task = Task {
                    let answer = await present(question)
                    self[film] = answer
                    asking[film] = nil
                    lastAnswered = .now
                    return answer
                }
                asking[film] = task
            }
            _ = await task.value
            try Task.checkCancellation()
        }
        guard self[film] == true else { throw FilmNotSent.declined }
    }

    /// Waits until `deadline`. Time spent reading the question isn't the model's, so its time starts again once the
    /// question is answered.
    func wait(until deadline: ContinuousClock.Instant) async throws {
        let allowed = deadline - .now
        var end = deadline
        while true {
            try await Task.sleep(until: end, clock: .continuous)
            for task in asking.values {
                _ = await task.value
            }
            guard let answered = lastAnswered, answered + allowed > end else { return }
            end = answered + allowed
        }
    }
}

enum FilmNotSent: Error, LocalizedError, Equatable {
    case declined, nobodyToAsk

    var errorDescription: String? {
        switch self {
        case .declined:
            "You chose not to send this film to AI labs. You can change that under Models in Settings."
        case .nobodyToAsk:
            "Studio has to ask you before it sends this film to an AI lab, and it could not show the question."
        }
    }
}

/// What Studio asks once for each film, before any of it first goes to a lab.
struct FilmLabQuestion: Equatable {
    let film: String
    /// The chosen models with the account each is reached through.
    let models: [String]

    var title: String {
        "Send “\(film)” to AI labs?"
    }

    var message: String {
        let now = models.isEmpty ? "" : "\n\nNow they are \(models.formatted(.list(type: .and)))."
        return "When you use a model on this film, or render a shot that a model writes for, Studio sends what that "
            + "job needs. That can be shot text, script passages, names and descriptions from Cast & World, pictures, "
            + "clips, voice lines, and still frames and sound from takes."
            + "\n\nIt goes to the models chosen under Models in Settings. Pictures and voices go to the model or voice "
            + "you pick for them." + now
            + "\n\nStudio asks once for each film. If you don’t send it, everything that needs no lab still works. You "
            + "can change the models, or this answer, under Models in Settings."
    }

    @MainActor static func review(_ question: Self) async -> Bool {
        let alert = NSAlert()
        alert.messageText = question.title
        alert.informativeText = question.message
        alert.addButton(withTitle: "Send")
        alert.addButton(withTitle: "Don’t Send").keyEquivalent = "\u{1b}"
        return await ModelLicenceNotice.accepted(alert)
    }
}

@MainActor extension StudioSession {
    /// The film the window is working on. Nil in a training set, and in the Blockout and Cockpit that belong to one.
    var filmInHand: ProductionProject? {
        switch workspace {
        case .training, .adapter, .shots, .cockpit: nil
        default: production
        }
    }

    /// Every request about a film passes here before any of it leaves the Mac. A server of the user's own isn't a lab.
    ///
    /// `film` is for work that outlives the screen it started on. Otherwise it is the film in the window.
    func requireFilmMayGo(to account: ModelAccount, film: ProductionProject? = nil) async throws {
        guard !demoMode, account.isLab, let film = film ?? filmInHand else { return }
        try await filmSharing.require(film.id, question: filmLabQuestion(film))
    }

    /// The same, for a picture or a voice from a lab. Nil is a voice made on the Mac.
    func requireFilmMayGo(to lab: Provider?, film: ProductionProject? = nil) async throws {
        guard let lab else { return }
        try await requireFilmMayGo(to: ModelAccount(rawValue: lab.rawValue), film: film)
    }

    /// Why a job that goes to a lab can't run on this film. Nil while the question is still open.
    func filmNotSentReason(for job: ModelJob) -> String? {
        guard !demoMode, model(for: job).account.isLab, let film = filmInHand,
              filmSharing[film.id] == false else { return nil }
        return FilmNotSent.declined.errorDescription
    }

    private func filmLabQuestion(_ film: ProductionProject) -> FilmLabQuestion {
        let chosen = ModelJob.allCases.filter { $0.readsFilms && $0.isChosenFromList }.map(model)
            .filter { $0.account.isLab && !$0.model.isEmpty }
            .map { "\(models.name(of: $0.model, on: $0.account)) (\(ProviderChoices.title($0.account)))" }
        return FilmLabQuestion(film: film.name, models: chosen.reduce(into: []) { names, name in
            if !names.contains(name) { names.append(name) }
        })
    }
}
