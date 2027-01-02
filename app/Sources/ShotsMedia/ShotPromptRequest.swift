import ConceptCore
import PrevisCore

/// What to ask a model for one shot's prompt, and how to turn an answer that fits into the prompt.
public struct ShotPromptRequest: Sendable {
    /// The prompt-writing skill of the shot's render model, and the task.
    public let instructions: String
    /// What the shot itself states.
    public let message: String
    public let form: AnswerForm<[String: String]>
    private let compile: @Sendable ([String: String], String, String?) -> ShotPrompt

    init(
        instructions: String, message: String, form: AnswerForm<[String: String]>,
        compile: @escaping @Sendable (_ written: [String: String], _ writtenBy: String, _ served: String?) -> ShotPrompt
    ) {
        self.instructions = instructions
        self.message = message
        self.form = form
        self.compile = compile
    }

    /// `model` is the one that was asked.
    public func prompt(from run: StageRun<[String: String]>, model: String) -> ShotPrompt {
        compile(run.output, model, run.servedModel)
    }
}
