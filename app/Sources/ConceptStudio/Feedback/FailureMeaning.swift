import ConceptCore
import Foundation

/// A model's reading of a failure the fixed table doesn't know. Known failures never come here.
struct FailureMeaning: Decodable, Equatable, Sendable {
    let meaning: String
    let next: String
    let setting: String

    private static let settings: [String: FailureFix] = [
        "modelAccounts": .settings(.modelAccounts), "models": .settings(.models),
        "huggingFace": .settings(.huggingFace), "runPod": .settings(.runPod), "setup": .settings(.setup),
        "notifications": .settings(.notifications), "compute": .compute,
    ]

    /// Where Studio can take the person. Nil when no setting is the fix.
    var fix: FailureFix? {
        Self.settings[setting]
    }

    static let form: AnswerForm<FailureMeaning> = {
        let text: JSONValue = .object(["type": .string("string")])
        let names = (settings.keys.sorted() + ["none"]).map(JSONValue.string)
        let setting: JSONValue = .object(["type": .string("string"), "enum": .array(names)])
        return AnswerForm(
            name: "FailureMeaning", schema: .strictObject([("meaning", text), ("next", text), ("setting", setting)])
        ) { reply in
            reply.meaning.isBlank ? ["Say in meaning what went wrong. It was empty."] : []
        }
    }()
}

@MainActor
extension StudioSession {
    /// The words of the open film and training set, and the person's names, which never go with a failure.
    var wordsKeptFromFailures: [String] {
        var words = [NSUserName(), NSFullUserName()] + [huggingFace.username].compactMap(\.self)
        if let production {
            words.append(production.name)
            for scene in production.scenes {
                words.append(scene.name)
                for shot in scene.shots {
                    words += [shot.name, shot.notes.description]
                    if let plan = try? production.plan(sceneID: scene.id, shot: shot, scene: scene) {
                        words.append(plan.shotText(for: shot))
                    }
                }
            }
            words += production.assets.flatMap { [$0.name, $0.title, $0.description] }
            words += (try? production.screenplay())?.script.passages.map(\.text) ?? []
        }
        if let project {
            words.append(project.directory.lastPathComponent)
            words += project.allMedia.flatMap { [$0.id, $0.caption] }
            words += project.job.concepts.flatMap { [$0.trigger] + $0.traitsToLearn }
        }
        return words
    }

    func textToExplain(_ failure: String) -> String {
        FailureRedaction.clean(failure, removing: wordsKeptFromFailures)
    }

    /// `text` is what `textToExplain` made and the person could read.
    func explainFailure(
        _ text: String, transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> FailureMeaning {
        try await ask(.explainFailure, about: [.text(text)], for: FailureMeaning.form, transport: transport).output
    }
}
