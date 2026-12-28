import PrevisCore
import ShotsMedia
import SwiftUI

struct SceneFinishControls: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit
    let item: SceneCut.Placement
    let placement: SceneEdit.Placement
    let finishes: [TakeRecord]
    let select: (SceneEdit.FinishOverride) -> Void
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Picker(
                    "Placement override",
                    selection: Binding(get: { placement.finishOverride }, set: { select($0) })
                ) {
                    Text("Scene setting · " + (edit.sceneFinish?.title ?? "No extra finish"))
                        .tag(SceneEdit.FinishOverride.inherit)
                    Text("Use original take").tag(SceneEdit.FinishOverride.source)
                    ForEach(SceneFinish.Settings.allCases, id: \.self) { setting in
                        Text(setting.title).tag(SceneEdit.FinishOverride.operation(setting))
                    }
                }.fixedSize()
            }
            if let status = item.finishStatus {
                Text(status).font(.callout).accessibilityLabel("Placement finish: " + status)
            }
            if placement.finish(using: edit.sceneFinish) != nil, item.url != nil {
                ServerlessPostButton(session: session, project: project, sceneID: scene.id, freeze: {
                    try await project.freezeFinish(scene: scene, edit: edit, placementID: item.id)
                }, title: "Review placement finish…")
            }
        }
    }
}
