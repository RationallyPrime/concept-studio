import Foundation
import PrevisCore

/// One question about a film's script. Terminal and the connector ask the same ones.
enum ScreenplayQuery: Equatable {
    /// The scene headings, without the pages under them.
    case outline
    case passage(String)
    case find(String)
    case heading(String)
    case scene(SceneID)
    case shot(ShotID, in: SceneID)
    /// Every word of it, only when someone asks for that.
    case everything
}

/// What a question gets back. Paths and prompts never appear here.
struct ScreenplayAnswer: Encodable {
    struct Near: Encodable {
        let id: String
        let kind: Screenplay.Kind
        let text: String
        let speaker: String?
    }

    struct SceneName: Encodable {
        let id: SceneID
        let name: String
        let number: Int
    }

    struct Link: Encodable {
        let sceneID: SceneID
        let sceneName: String?
        /// Names the saved cut the placements were read from.
        let cutRevision: String?
        let shotID: ShotID?
        let shotName: String?
        let chosenTakeID: String?
        let state: ScreenplayCoverage.State
        let placements: [ProductionInspection.Placement]
        let problem: String?
    }

    /// The character the director named for a speaker.
    struct Voice: Encodable {
        let characterID: UUID
        let character: String
        let chosenVoice: String?
        let approvedPerformanceID: UUID?
        let saysThisLine: Bool
    }

    struct Passage: Encodable {
        let id: String
        let linkID: UUID?
        let line: Int
        let kind: Screenplay.Kind
        let text: String
        let speaker: String?
        /// Absent until the director has said who the speaker is.
        let voice: Voice?
        let headingID: String?
        let heading: String?
        /// The film's scenes for these words: the passage's own, or those confirmed for its heading.
        let scenes: [SceneName]
        /// Absent when nobody has linked these words, or their heading, to anything.
        let coverage: ScreenplayCoverage.State?
        let links: [Link]
        var before: [Near]?
        var after: [Near]?
    }

    struct Heading: Encodable {
        let id: String
        let line: Int
        let text: String
        let scenes: [SceneName]
        let passages: Int
        let passagesLinkedToShots: Int
        /// Of the action, sounds and spoken lines under it. Names and notes aren't filmed, so they aren't counted.
        let passagesInCut: Int
        let passagesPlanned: Int
        let passagesWithoutShot: Int
    }

    /// A confirmed link whose words can't be placed in the script as it is now.
    struct Review: Encodable {
        let linkID: UUID
        /// What happened to the words: `changed`, `unclear` or `gone`.
        let reason: String
        let text: String
        let speaker: String?
        let heading: String?
        let confirmedInRevision: String
        /// Where the words could be now: what replaced them, or each passage that says the same.
        let candidates: [Near]
        let targets: [ScreenplayLinks.Target]
    }

    let film: String
    let screenplay: String
    let revision: String
    var headings: [Heading]?
    var passages: [Passage]?
    /// Links confirmed before a rewrite whose passages are still in no doubt.
    let linksKeptThroughRewrite: Int
    let linksToReview: [Review]
}

extension ProductionProject {
    func answer(_ query: ScreenplayQuery, nearby: Int = 2) async throws -> ScreenplayAnswer {
        guard let screenplay = try screenplay() else {
            throw StudioError
                .message("This film has no screenplay. Add a Fountain file in Studio with Add screenplay….")
        }
        let script = screenplay.script
        let found = try passages(for: query, in: screenplay)
        let read = query == .outline ? Array(script.passages.indices) : found
        let wanted = read.flatMap { screenplay.targets(at: $0).map(\.sceneID) + screenplay.scenes(at: $0) }
        let coverage = try await ScreenplayCoverage(self, scenes: Set(wanted))
        var answer = ScreenplayAnswer(
            film: name, screenplay: screenplay.name, revision: script.revision,
            linksKeptThroughRewrite: screenplay.keptThroughRewrite,
            linksToReview: screenplay.needingReview.map { review($0, in: screenplay) }
        )
        if query == .outline {
            answer.headings = found.map { index in
                let under = script.passages(under: index).dropFirst()
                let tally = ScreenplayTally(under, in: screenplay, coverage: coverage)
                return .init(
                    id: script.passages[index].id, line: script.passages[index].line,
                    text: script.passages[index].text, scenes: names(screenplay.scenes(at: index)),
                    passages: under.count,
                    passagesLinkedToShots: under.count { screenplay.targets(at: $0).contains { $0.shotID != nil } },
                    passagesInCut: tally.inCut.count, passagesPlanned: tally.planned.count,
                    passagesWithoutShot: tally.withoutShot.count
                )
            }
            return answer
        }
        let shows = switch query {
        case .passage, .find, .shot: true
        default: false
        }
        answer.passages = found.map { index in
            var passage = report(index, in: screenplay, coverage: coverage)
            if shows, nearby > 0 {
                passage.before = near(max(0, index - nearby) ..< index, in: script)
                passage.after = near(index + 1 ..< min(script.passages.count, index + 1 + nearby), in: script)
            }
            return passage
        }
        return answer
    }

    private func voice(at index: Int, in screenplay: ProductionScreenplay) -> ScreenplayAnswer.Voice? {
        guard let speaker = screenplay.script.passages[index].speaker, let voice = voice(
            of: speaker, saying: screenplay.script.lines(in: screenplay.script.speech(at: index)), in: screenplay
        ) else { return nil }
        return .init(
            characterID: voice.character.id, character: voice.character.name, chosenVoice: voice.chosen?.label,
            approvedPerformanceID: voice.approved?.id, saysThisLine: voice.saysTheseWords
        )
    }

    private func review(
        _ link: ScreenplayLinks.Link, in screenplay: ProductionScreenplay
    ) -> ScreenplayAnswer.Review {
        let doubt = screenplay.doubt(about: link)
        let reason = switch doubt {
        case .changed: "changed"
        case .unclear: "unclear"
        case .gone: "gone"
        }
        return .init(
            linkID: link.id, reason: reason, text: link.passage.text, speaker: link.passage.speaker,
            heading: link.passage.heading, confirmedInRevision: link.passage.revision,
            candidates: doubt.candidates.flatMap { near($0 ..< $0 + 1, in: screenplay.script) }, targets: link.targets
        )
    }

    private func passages(for query: ScreenplayQuery, in screenplay: ProductionScreenplay) throws -> [Int] {
        let script = screenplay.script
        switch query {
        case .outline: return script.passages.indices.filter { script.passages[$0].kind == .heading }
        case .everything: return Array(script.passages.indices)
        case let .find(words): return script.search(words)
        case let .passage(id): return try [index(of: id, in: script)]
        case let .heading(id):
            let index = try index(of: id, in: script)
            guard script.passages[index].kind == .heading else {
                throw StudioError.message("That passage isn’t a scene heading.")
            }
            return script.passages(under: index)
        case let .scene(id):
            guard scenes.contains(where: { $0.id == id }) || brokenScenes.contains(where: { $0.id == id }) else {
                throw StudioError.message("Use a scene ID from production inspect.")
            }
            return script.passages.indices.filter { screenplay.scenes(at: $0).contains(id) }
        case let .shot(shot, scene):
            guard scenes.first(where: { $0.id == scene })?.shots.contains(where: { $0.id == shot }) == true else {
                throw StudioError.message("Use a shot ID from production inspect.")
            }
            return screenplay.passages(for: scene, shot: shot)
        }
    }

    private func index(of id: String, in script: Screenplay) throws -> Int {
        guard let index = script.index(of: id) else {
            throw StudioError.message(
                id.hasPrefix(script.revision.prefix(8) + "-") ? "There is no passage with that ID in the screenplay."
                    : "The screenplay has changed since that passage ID was read. Find the passage again."
            )
        }
        return index
    }

    private func names(_ ids: [SceneID]) -> [ScreenplayAnswer.SceneName] {
        ids.compactMap { id in
            scenes.firstIndex { $0.id == id }.map { .init(id: id, name: scenes[$0].name, number: $0 + 1) }
        }
    }

    private func near(_ range: Range<Int>, in script: Screenplay) -> [ScreenplayAnswer.Near] {
        script.passages[range].map { .init(id: $0.id, kind: $0.kind, text: $0.text, speaker: $0.speaker) }
    }

    private func report(
        _ index: Int, in screenplay: ProductionScreenplay, coverage: ScreenplayCoverage
    ) -> ScreenplayAnswer.Passage {
        let passage = screenplay.script.passages[index]
        let heading = screenplay.script.heading(of: index)
        let targets = screenplay.targets(at: index)
        let scenes = screenplay.scenes(at: index)
        return .init(
            id: passage.id, linkID: screenplay.link(at: index)?.id, line: passage.line, kind: passage.kind,
            text: passage.text, speaker: passage.speaker, voice: voice(at: index, in: screenplay),
            headingID: heading?.id, heading: heading?.text,
            scenes: names(scenes), coverage: coverage.state(for: targets) ?? (scenes.isEmpty ? nil : .sceneOnly),
            links: targets.compactMap { target in
                guard let row = coverage.row(for: target) else { return nil }
                return .init(
                    sceneID: target.sceneID, sceneName: row.scene?.scene.name, cutRevision: row.scene?.revision,
                    shotID: target.shotID, shotName: row.shot?.name, chosenTakeID: row.takeID, state: row.state,
                    placements: row.placements, problem: row.problem
                )
            }
        )
    }
}
