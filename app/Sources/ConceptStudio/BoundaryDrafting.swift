import ConceptCore
import Foundation

@MainActor
extension StudioSession {
    /// How many training pictures a draft is shown, chosen evenly across the set.
    static let boundaryPictureLimit = 8

    func draftBoundary(
        description: String,
        apply: @escaping @MainActor (BoundaryDraft) -> Bool,
        onFailure: (@MainActor (String) -> Void)? = nil
    ) {
        perform("Drafting your learning boundary…") {
            do {
                let draft = try await self.boundaryDraft(description)
                self.message = apply(draft) ? "Draft ready. Check what should be learned, then save your decision." : ""
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if let onFailure {
                    onFailure(Self.describe(error))
                    self.message = ""
                } else {
                    throw error
                }
            }
        }
    }

    /// Drafts what the trigger should mean from the person's words and a few of their training pictures.
    func boundaryDraft(
        _ description: String, transport: any HTTPStreamingTransport = URLSessionTransport()
    ) async throws -> BoundaryDraft {
        if demoMode {
            return BoundaryDraft(
                learn: ["distinctive facial identity"],
                describe: Concept.defaultAttributesToDescribe,
                decisions: [BoundaryDecision(
                    detail: "clothing",
                    decision: "Describe it so it can change in new images."
                )]
            )
        }
        var subject: [UserContent] = [.text(description)]
        let pictures = DatasetAdvice.sample(project?.images ?? [], atMost: Self.boundaryPictureLimit)
        for (index, image) in pictures.enumerated() {
            subject.append(.text("Training picture \(index + 1):"))
            subject += try await StudioAssistant.adviceContent(image.url)
        }
        return try await ask(
            .draftBoundary, about: subject, for: AnswerForm(name: "BoundaryDraft", schema: BoundaryDraft.schema),
            transport: transport
        ).output
    }
}
