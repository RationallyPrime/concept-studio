import PrevisCore
import SwiftUI

struct ShotReviewSelection {
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let takes: [TakeRecord]
    let selected: UUID
    let readOnly: Bool
    var openingRepair = false
    let didChoose: (UUID) -> Void
}

struct ShotPrimaryAction: PreferenceKey {
    struct Action {
        let title: String
        var context: String?
        var detail: String?
        var disabled = false
        /// Why the action is disabled; the button shows it on hover.
        var disabledReason: String?
        /// Tooltip when enabled, such as identifying a paid operation.
        var help: String?
        let run: @MainActor () -> Void
    }

    static var defaultValue: Action? {
        nil
    }

    static func reduce(value: inout Action?, nextValue: () -> Action?) {
        value = nextValue() ?? value
    }
}

struct ShotFooterButton: View {
    let action: ShotPrimaryAction.Action

    var body: some View {
        Button(action.title, action: action.run)
            .buttonStyle(PrintButtonStyle(kind: .primary)).disabled(action.disabled)
            .help(action.disabled ? action.disabledReason ?? "" : action.help ?? "")
            .keyboardShortcut(.return, modifiers: .command)
            .fixedSize(horizontal: true, vertical: false)
    }
}

struct ProductionShotWorkspace: View {
    let session: StudioSession
    let review: (ShotReviewSelection) -> Void

    var body: some View {
        if let project = session.production, let store = session.sceneShots, let scene = store.currentScene {
            if session.editingBlockout || store.currentShot == nil {
                ShotsWorkspaceView(session: session)
                    .environment(\.productionCast, project.assets)
                    .preference(key: ShotPrimaryAction.self, value: .init(
                        title: "Return to shot", disabled: store.currentShot == nil
                    ) {
                        if session.flushShots() { session.editingBlockout = false }
                    })
            } else if let shot = store.currentShot {
                ShotPage(
                    session: session,
                    project: project,
                    store: store,
                    scene: scene,
                    shot: shot,
                    editBlocking: { session.editingBlockout = true },
                    review: review
                )
                .id(shot.id)
            }
        }
    }
}
