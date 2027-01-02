import ConceptCore
import Foundation

/// The one way a button asks a model: gather what the job's description wants, then ask. Nothing here changes a
/// film. The caller does that with an answer that fits, so after a failure the person's words are as they were.
@MainActor extension StudioSession {
    /// The facts `job` wants, from `read`, with the ones the chosen model can't take in left out.
    func gatherFacts(
        for job: ModelJob, read: (ModelFact.Kind) async throws -> [ModelFact]
    ) async throws -> ModelFacts {
        let choice = model(for: job)
        return try await brief(for: job).gather(
            takes: models.traits(for: choice.model, on: choice.account).takes, read: read
        )
    }

    /// Sends the job to the model chosen for it and returns an answer that fits `form`. When the second answer
    /// doesn't fit either, it throws the reason, which `FailureNotice` puts in plain words.
    ///
    /// - Parameters:
    ///   - subject: What the job is about, such as the shot to check. Always sent whole.
    ///   - adding: Instructions only this request needs, after the job's own.
    ///   - film: The film the material is from. Without it, the one in the window now.
    func ask<Reply>(
        _ job: ModelJob, about subject: [UserContent], knowing facts: ModelFacts = ModelFacts(),
        adding: String = "", for form: AnswerForm<Reply>, film: ProductionProject? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> StageRun<Reply> {
        var brief = try brief(for: job)
        if !adding.isBlank { brief.instructions += "\n\n" + adding }
        let endpoint = try await promptEndpoint(for: job, film: film, transport: transport)
        try Task.checkCancellation()
        return try await brief.ask(subject, knowing: facts, for: form, from: endpoint)
    }

    private func brief(for job: ModelJob) throws -> ModelBrief {
        guard let brief = models.brief(for: job) else {
            throw StudioError.message("“\(job.title)” has no instructions in this version of Studio.")
        }
        return brief
    }

    /// What the model chosen for `job` can't do with what the job sends it, for a line beside the choice.
    func mediaNotes(for job: ModelJob) -> [String] {
        let choice = model(for: job)
        guard !choice.model.isEmpty else { return [] }
        let name = models.name(of: choice.model, on: choice.account)
        let takes = models.traits(for: choice.model, on: choice.account).takes
        var notes: [String] = []
        if job.sendsPictures, let takes, !takes.contains(.pictures) { notes.append("\(name) can’t look at pictures.") }
        if job.sendsSound, takes?.contains(.sound) != true {
            notes.append(takes == nil ? "Studio doesn’t know whether \(name) can hear, so it won’t get the sound."
                : "\(name) can’t hear the sound.")
        }
        if job.sendsClips {
            if models.seesFrames(choice.model, on: choice.account) {
                notes.append("\(name) sees still frames from a clip and won't hear it.")
            } else if let takes, !takes.contains(.sound) {
                notes.append("\(name) doesn't hear the sound of a clip.")
            }
        }
        return notes
    }
}

extension [ModelFacts.LeftOut] {
    /// A few of them by name, and how many more there are.
    var summary: String {
        let named = prefix(3).map(\.sentence).joined(separator: " ")
        return count > 3 ? named + " And \(count - 3) more." : named
    }
}

extension ModelFacts.LeftOut {
    /// What was left out and why, for the person who asked.
    var sentence: String {
        switch reason {
        case .noRoom: "\(name): too long to fit in this request."
        case .cannotTake(.sound): "\(name): the chosen model can’t hear it."
        case .cannotTake: "\(name): the chosen model can’t look at it."
        case let .unreadable(reason): "\(name): could not be read. \(reason)"
        }
    }
}
