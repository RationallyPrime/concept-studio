import ConceptCore
import PrevisCore
import SwiftUI

/// Compares one shot's words with what the film says around it. Only text goes along: no media, paths or Hub names.
struct ShotWordingCheck {
    struct Conflict: Decodable, Equatable {
        /// The phrase in the shot.
        let words: String
        /// The fact that says otherwise, and the phrase it says it with.
        let name: String
        let detail: String
    }

    struct Reply: Decodable {
        let conflicts: [Conflict]
    }

    let shot: String
    let name: String
    let facts: ModelFacts

    /// Nil when the shot has no words, or the film has nothing to compare them with.
    @MainActor init?(
        _ film: FilmFacts, place: FactPlace, name: String, words: String, session: StudioSession
    ) async throws {
        guard !words.isBlank else { return nil }
        let facts = try await session.gatherFacts(for: .checkWording) { try await film.read($0, about: place) }
        guard !facts.sent.isEmpty || !facts.leftOut.isEmpty else { return nil }
        shot = words
        self.name = name
        self.facts = facts
    }

    /// Every conflict has to quote both texts exactly, so the model can't put words in the director's mouth.
    var form: AnswerForm<Reply> {
        let text: JSONValue = .object(["type": .string("string")])
        let conflict = JSONValue.strictObject([("words", text), ("name", text), ("detail", text)])
        return AnswerForm(name: "ShotWording", schema: .strictObject([
            ("conflicts", .object(["type": .string("array"), "items": conflict])),
        ])) { [shot, facts] reply in
            reply.conflicts.flatMap { conflict -> [String] in
                var problems: [String] = []
                if conflict.words.isBlank || !shot.contains(conflict.words) {
                    problems.append("“\(conflict.words)” is not in the shot. Copy words from the shot exactly.")
                }
                if Self.fact(of: conflict, in: facts) == nil {
                    problems.append("“\(conflict.detail)” is not in a fact named “\(conflict.name)”. Copy name and "
                        + "detail from one fact exactly.")
                }
                return problems
            }
        }
    }

    /// Two shots can share a name, so the quoted words decide which one is meant.
    static func fact(of conflict: Conflict, in facts: ModelFacts) -> ModelFact? {
        guard !conflict.detail.isBlank else { return nil }
        return facts.sent.first { $0.name == conflict.name && $0.text?.contains(conflict.detail) == true }
    }

    @MainActor func conflicts(
        using session: StudioSession, film: ProductionProject? = nil,
        transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> [Conflict] {
        try await session.ask(
            .checkWording, about: [.text("The shot to check: \(name)\n\n\(shot)")], knowing: facts, for: form,
            film: film, transport: transport
        ).output.conflicts
    }
}

struct ShotWordingCheckView: View {
    let session: StudioSession
    let film: FilmFacts
    let place: FactPlace
    let name: String
    let words: String
    var transport: any HTTPStreamingTransport = URLSessionTransport()
    @State private var check: ShotWordingCheck?
    @State private var checking = false
    @State private var conflicts: [ShotWordingCheck.Conflict]?
    @State private var problem: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let check {
                Button(checking ? "Checking…" : "Check shot wording") { checking = true }
                    .disabled(checking || unavailable != nil || check.facts.sent.isEmpty)
                if let unavailable {
                    Text(unavailable)
                } else if !check.facts.sent.isEmpty {
                    Text("Compares this shot with \(compared(check)). Sends their text to the model chosen under "
                        + "Models. Charges may apply.")
                }
                if !check.facts.leftOut.isEmpty {
                    Text("Left out").bold()
                    ForEach(Array(check.facts.leftOut.enumerated()), id: \.offset) { _, item in
                        Text(verbatim: item.sentence)
                    }
                }
                if let conflicts { results(conflicts, in: check) }
            }
            if let problem { FailureNotice(problem) }
        }
        .font(.caption)
        .fixedSize(horizontal: false, vertical: true)
        .task(id: session.model(for: .checkWording).model) { await gather() }
        .task(id: checking) {
            guard checking else { return }
            defer { checking = false }
            problem = nil
            conflicts = nil
            // The neighbouring shots or the script may have changed since the page opened.
            await gather()
            guard let check, !check.facts.sent.isEmpty, problem == nil else { return }
            do {
                conflicts = try await check.conflicts(using: session, film: film.project, transport: transport)
            } catch {
                if !Task.isCancelled { problem = StudioSession.describePromptError(error) }
            }
        }
    }

    @ViewBuilder private func results(
        _ conflicts: [ShotWordingCheck.Conflict], in check: ShotWordingCheck
    ) -> some View {
        if conflicts.isEmpty { Text("The model found no direct contradictions.") }
        ForEach(Array(conflicts.enumerated()), id: \.offset) { _, conflict in
            let fact = ShotWordingCheck.fact(of: conflict, in: check.facts)
            Text(verbatim: "“\(conflict.words)”").bold().foregroundStyle(InstantPrint.attentionText)
            Text(verbatim: "\(conflict.name) · “\(conflict.detail)”")
            if let fact { Text(verbatim: fact.source).foregroundStyle(.secondary) }
        }
        if !conflicts.isEmpty { Text("Keep intentional changes or edit the shot in Setup.") }
    }

    private var unavailable: String? {
        session.promptModelUnavailableReason(for: .checkWording)
    }

    private func compared(_ check: ShotWordingCheck) -> String {
        check.facts.sent.map(\.name).formatted(.list(type: .and))
    }

    private func gather() async {
        do {
            check = try await ShotWordingCheck(film, place: place, name: name, words: words, session: session)
        } catch {
            if !Task.isCancelled { problem = StudioSession.describe(error) }
        }
    }
}
