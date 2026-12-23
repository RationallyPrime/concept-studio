import PrevisCore
import SwiftUI

/// Moves one scene within the film. Scene numbers follow the order.
struct SceneOrderMenu: View {
    let session: StudioSession
    let project: ProductionProject
    let index: Int

    var body: some View {
        let scenes = project.scenes
        Menu {
            Button("Move earlier") { move(before: scenes[index - 1].id) }.disabled(index == 0)
            Button("Move later") {
                move(before: scenes.indices.contains(index + 2) ? scenes[index + 2].id : nil)
            }.disabled(index == scenes.count - 1)
            Menu("Move before") {
                ForEach(Array(scenes.enumerated()), id: \.element.id) { position, scene in
                    if position != index, position != index + 1 {
                        Button("\(position + 1). \(scene.name)") { move(before: scene.id) }
                    }
                }
                if index != scenes.count - 1 { Button("End of the film") { move(before: nil) } }
            }
        } label: {
            Image(systemName: "arrow.up.arrow.down")
        }
        .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
        .disabled(!project.isWritable)
        .help("Move this scene").accessibilityLabel("Move \(scenes[index].name)")
    }

    private func move(before next: SceneID?) {
        guard session.flushShots(), var current = session.production, current.id == project.id else { return }
        do {
            try current.moveScene(project.scenes[index].id, before: next)
            session.production = current
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}
