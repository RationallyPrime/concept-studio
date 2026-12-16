import SwiftUI

struct TakeChoiceModifier: ViewModifier {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: String
    let shotID: String
    @Binding var requested: UUID?
    let onChoose: (UUID) -> Void
    let onError: (Error) -> Void
    @State private var pending: TakeChoice?

    func body(content: Content) -> some View {
        content
            .task(id: requested) {
                guard let requested else { return }
                do {
                    let choice = try await project.prepareChoice(sceneID: sceneID, shotID: shotID, takeID: requested)
                    try Task.checkCancellation()
                    if choice.affected.isEmpty { apply(choice) } else { pending = choice }
                } catch is CancellationError {
                } catch {
                    self.requested = nil
                    onError(error)
                }
            }
            .alert("Replace the chosen take?", isPresented: Binding(
                get: { pending != nil }, set: { if !$0 { pending = nil; requested = nil } }
            ), presenting: pending) { choice in
                Button("Keep current take", role: .cancel) {}.keyboardShortcut(.defaultAction)
                Button("Accept trims and choose") { apply(choice) }
            } message: { choice in
                Text(choice.affected.joined(separator: "\n"))
            }
    }

    private func apply(_ choice: TakeChoice) {
        defer { requested = nil }
        do {
            try project.commitChoice(choice)
            session.editHistory(for: sceneID).record("take choice", from: choice.original, to: choice.proposed)
            onChoose(choice.takeID)
        } catch { onError(error) }
    }
}
