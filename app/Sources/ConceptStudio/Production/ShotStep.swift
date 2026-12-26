import PrevisCore
import SwiftUI

enum ShotStep: Int, CaseIterable {
    case setup = 1, cast, staging, takes

    var title: String {
        switch self {
        case .setup: "Setup"
        case .cast: "Cast & References"
        case .staging: "Staging"
        case .takes: "Takes"
        }
    }
}

extension StudioWorkspace {
    var isOpenScene: Bool {
        switch self {
        case .sceneEdit, .sceneShots: true
        default: false
        }
    }
}

extension StudioSession {
    func showsSteps(for shotID: ShotID, in sceneID: SceneID) -> Bool {
        guard case let .sceneShots(_, openSceneID) = workspace else { return false }
        return sceneID == openSceneID && sceneShots?.currentShotID == shotID
    }

    func showShotStep(_ step: ShotStep) {
        guard !editingBlockout || flushShots() else { return }
        editingBlockout = false
        shotStep = step
    }

    func newProductionShot(in sceneID: SceneID) {
        guard let store = sceneShots, store.currentSceneID == sceneID, !store.isReadOnly else { return }
        do {
            let shotID = store.newID("shot")
            try store.perform([
                .addShot(sceneID, id: shotID, name: "New shot", cameraMarkID: store.newID("camera")),
                .setCanvas(shotID, (production?.defaultShape ?? .portrait).startingCanvas),
                .setRenderModel(shotID, store.defaultRenderModel),
                .setShotReferenceAssets(shotID, production?.sceneCast(sceneID).map(\.slug) ?? []),
            ])
            openScene(sceneID, shotID: shotID)
        } catch { errorMessage = Self.describe(error) }
    }
}

struct ShotColumnHeading: View {
    let title: String

    let help: String?

    init(_ title: String, help: String? = nil) {
        self.title = title
        self.help = help
    }

    var body: some View {
        HStack(spacing: 4) {
            Text(title).font(.headline).accessibilityAddTraits(.isHeader)
            if let help { ShotInfo(help) }
        }
    }
}

struct ShotStepColumns<Left: View, Center: View, Right: View>: View {
    var minimumSideWidth: CGFloat = 0
    var sideFraction: CGFloat = 0.245
    @ViewBuilder let left: Left
    @ViewBuilder let center: Center
    @ViewBuilder let right: Right

    var body: some View {
        GeometryReader { box in
            let side = min(300, max(minimumSideWidth, box.size.width * sideFraction))
            HStack(spacing: 0) {
                column(left).frame(width: side)
                Divider()
                column(center)
                Divider()
                column(right).frame(width: side)
            }
        }
        .instantPrintGround()
    }

    private func column(_ content: some View) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) { content }
                .frame(maxWidth: .infinity, alignment: .topLeading).padding(14)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}
