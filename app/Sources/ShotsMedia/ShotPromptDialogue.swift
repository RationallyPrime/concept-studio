import Foundation
import PrevisCore

public extension PromptFacts {
    struct Dialogue: Codable, Sendable, Equatable {
        public var startFrame: Int
        public var speaker: String
        public var text: String

        public init(startFrame: Int, speaker: String, text: String) {
            self.startFrame = startFrame
            self.speaker = speaker
            self.text = text
        }

        static func lines(
            in shot: Shot,
            subjects: [Subject],
            references: [Reference],
            cast: [CastReference] = []
        ) -> [Self] {
            let tags = ReferencePromptTemplate.entitySubjectTags(in: references)
            var castNames: [EntityID: String] = [:]
            for entry in cast {
                for id in entry.entityIDs where castNames[id] == nil {
                    castNames[id] = entry.name
                }
            }
            return shot.dialogue.sorted { $0.startFrame < $1.startFrame }.compactMap { line in
                guard !line.text.isEmpty else { return nil }
                return Self(
                    startFrame: line.startFrame,
                    speaker: line.speakerID.flatMap { tags[$0] ?? castNames[$0] }
                        ?? name(of: line.speakerID, subjects: subjects),
                    text: line.text
                )
            }
        }

        private static func name(of id: EntityID?, subjects: [Subject]) -> String {
            guard let id, let speaker = subjects.first(where: { $0.entityID == id }) else {
                return "an off-screen voice"
            }
            let peers = subjects.filter { $0.noun == speaker.noun && $0.appearance == speaker.appearance }
            if peers.count > 1, let index = peers.firstIndex(where: { $0.entityID == id }) {
                return "\(speaker.noun) number \(index + 1)"
            }
            return speaker.appearance.map { "\(speaker.noun) (\($0))" } ?? speaker.noun
        }
    }
}

extension PromptFacts {
    var dialogueText: String {
        (dialogue ?? []).map { line in
            let time = FrameGrid.time(ofFrame: line.startFrame)
            let stamp = String(format: "%02d:%06.3f", Int(time / 60), time.truncatingRemainder(dividingBy: 60))
            return "\nAt \(stamp), \(line.speaker) says: “\(line.text)”"
        }.joined()
    }

    var dialogueInstruction: String {
        dialogue == nil ? "" : "The app inserts the timed dialogue. Do not write any spoken lines. "
    }

    /// Authored lines are inserted verbatim after the model has written its sections.
    func modelFactsJSON() throws -> String {
        var facts = self
        facts.dialogue = nil
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let json = try String(bytes: encoder.encode(facts), encoding: .utf8) else {
            throw ShotsMediaError("The shot's prompt facts couldn't be written as JSON.")
        }
        return json
    }

    /// LTX-2.5 receives requested speech (`dialogue`), cast relationships, and keys as structured facts.
    func ltxFactsJSON() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        guard let json = try String(bytes: encoder.encode(self), encoding: .utf8) else {
            throw ShotsMediaError("The shot's prompt facts couldn't be written as JSON.")
        }
        return json
    }

    func promptSections(keys: [String], texts: [String], dialogueKey: String) -> [PromptSection] {
        zip(keys, texts).map { key, text in
            if key == dialogueKey { return PromptSection(key: key, text: text + dialogueText) }
            if key == "non_diegetic_music", dialogue != nil,
               music.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return PromptSection(key: key, text: "N/A")
            }
            return PromptSection(key: key, text: text)
        }
    }
}
