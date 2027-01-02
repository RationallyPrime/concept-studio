import ConceptCore
import Foundation

@MainActor extension StudioSession {
    /// A line in a character's voice. What the AI app leaves out comes from the character's casting.
    func voiceJob(_ work: AgentWork, film: ProductionProject, quoteOnly: Bool) async throws -> PreparedAgentJob {
        let role = try AgentWork.worldItem(work.at)
        guard let character = film.assets.first(where: { $0.id == role }) else {
            throw StudioError.message("Cast & World has no character at this address.")
        }
        try film.requireWritable()
        let request = try VoiceAuditionRequest(work, casting: character.voiceCasting ?? CharacterVoiceCasting())
        guard let most = MostItCanCost(voice: request) else {
            throw StudioError.message("\(request.voiceID) is a recording on this Mac. It can’t say new lines.")
        }
        let id = UUID()
        let job = AgentJob(
            id: id, kind: .voice, title: "\(character.name), spoken by \(request.voiceID)", most: most
        )
        if quoteOnly {
            return PreparedAgentJob(
                job: job, needs: Self.voiceNeeds(request.provider),
                run: { nil }
            )
        }
        if let lab = request.provider.keyProvider {
            guard try keyStore.apiKey(for: lab)?.isBlank == false else {
                throw missingAccounts(["a \(request.provider.displayName) key"])
            }
            // A no stops here with its reason. Nothing else can speak the line.
            try requireAnswer(about: ModelAccount(rawValue: lab.rawValue), film: film)
            try await requireFilmMayGo(to: lab, film: film)
        }
        return PreparedAgentJob(job: job, result: "world/\(role.uuidString)") { [self] in
            do {
                let record = try await recordVoice(
                    request, as: id, for: role, in: film, keepsScript: true, transport: filmAccounts.web
                )
                return request.estimatedUSD(seconds: record.audioFormat.durationSeconds)
            } catch {
                throw cameBeforeAnyVoice(error) ? AgentJobFailure(cost: 0, reason: Self.describe(error)) : error
            }
        }
    }
}

extension StudioSession {
    private static func voiceNeeds(_ provider: VoiceCastingProvider) -> String {
        let charges = provider.price.map { "\(provider.displayName) charges for \($0.chargesFor)." }
        return ["No GPU.", charges, provider.limits].compactMap(\.self).joined(separator: " ")
    }
}

private extension VoiceAuditionRequest {
    init(_ work: AgentWork, casting: CharacterVoiceCasting) throws {
        let lines = (work.lines ?? casting.lines).filter { !$0.isBlank }
        guard !lines.isEmpty else {
            throw StudioError.message("Give the words to say as “lines”. This character’s casting has none yet.")
        }
        let voices = casting.availableVoices()
        let entry: VoiceCatalogEntry
        if let name = work.voice {
            let named = voices.filter {
                $0.id.caseInsensitiveCompare(name) == .orderedSame
                    || $0.voiceID.caseInsensitiveCompare(name) == .orderedSame
            }
            guard named.count == 1 else {
                throw StudioError.message(
                    "Choose one of these voices: \(voices.map(\.id).joined(separator: ", ")). Nothing was started."
                )
            }
            entry = named[0]
        } else if let chosen = casting.chosenVoice {
            entry = VoiceCatalogEntry(provider: chosen.provider, voiceID: chosen.voiceID)
        } else {
            throw StudioError.message("This character has no chosen voice. Name one as “voice”.")
        }
        if work.direction != nil, !entry.provider.takesDirection {
            throw StudioError.message(
                "\(entry.provider.displayName) takes no written direction. Leave “direction” out, or put tags such "
                    + "as [pause] in the lines. Nothing was started."
            )
        }
        self.init(
            provider: entry.provider, voiceID: entry.voiceID, lines: lines,
            direction: work.direction ?? casting.direction, language: casting.language
        )
    }
}

/// Whether the lab certainly made no sound, so it has nothing to charge for.
private func cameBeforeAnyVoice(_ error: any Error) -> Bool {
    switch error {
    case is ConfigurationError, is FilmNotSent, ModelError.missingKey: true
    case let ModelError.http(status, _): [401, 402, 403, 404, 429].contains(status)
    default: false
    }
}
