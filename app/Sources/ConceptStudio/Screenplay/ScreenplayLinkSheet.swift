import PrevisCore
import SwiftUI

/// Chooses the scene and shots for a passage. Nothing is ticked that the director hasn't linked before.
struct ScreenplayLinkSheet: View {
    let project: ProductionProject
    let screenplay: ProductionScreenplay
    let selection: ClosedRange<Int>
    let save: (_ added: Set<ScreenplayLinks.Target>, _ removed: Set<ScreenplayLinks.Target>) -> Void
    private let original: Set<ScreenplayLinks.Target>
    private let missing: [ScreenplayLinks.Target]
    @Environment(\.dismiss) private var dismiss
    @State private var targets: Set<ScreenplayLinks.Target>
    @State private var sceneID: SceneID
    @State private var movies: [ShotID: URL] = [:]

    init(
        project: ProductionProject, screenplay: ProductionScreenplay, selection: ClosedRange<Int>,
        save: @escaping (Set<ScreenplayLinks.Target>, Set<ScreenplayLinks.Target>) -> Void
    ) {
        self.project = project
        self.screenplay = screenplay
        self.selection = selection
        self.save = save
        let linked = Set(selection.flatMap(screenplay.targets))
        original = linked
        missing = screenplay.missing(from: project.scenes, in: selection)
        _targets = State(initialValue: linked)
        // The scene confirmed for this passage or its heading. A name that looks right is not a reason to pick one.
        let known = selection.lazy.flatMap(screenplay.scenes).first { id in project.scenes.contains { $0.id == id } }
        _sceneID = State(initialValue: known ?? "")
    }

    private var scene: PrevisScene? {
        project.scenes.first { $0.id == sceneID }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Link to the film").font(.system(size: 18, weight: .bold)).accessibilityAddTraits(.isHeader)
            Text(ScreenplayText.styled(selection.map { screenplay.script.passages[$0].text }.joined(separator: "\n")))
                .font(.system(size: 13, design: .monospaced)).lineLimit(4)
                .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                .background(InstantPrint.chip, in: RoundedRectangle(cornerRadius: 5))
            Picker("Scene", selection: $sceneID) {
                Text("Choose a scene").tag("")
                ForEach(Array(project.scenes.enumerated()), id: \.element.id) { index, scene in
                    Text("\(index + 1). \(scene.name)").tag(scene.id)
                }
            }
            if let scene { shots(scene) } else { Spacer() }
            if !missing.isEmpty { gone }
            HStack {
                Text(summary).font(.callout).foregroundStyle(StudioStyle.supportingText)
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Save links") { save(targets.subtracting(original), original.subtracting(targets)); dismiss() }
                    .keyboardShortcut(.defaultAction).disabled(targets == original)
            }
        }
        .padding(20).frame(width: 560, height: 560)
        .foregroundStyle(InstantPrint.ink).background(InstantPrint.paper).environment(\.colorScheme, .light)
        .task(id: sceneID) {
            guard let scene, let edit = try? project.edit(for: scene.id) else { return }
            movies = (try? project.chosenMovies(for: scene.id, edit: edit)) ?? [:]
        }
    }

    private func shots(_ scene: PrevisScene) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 8) {
                Toggle("The whole scene", isOn: linked(.init(sceneID: scene.id)))
                Text("Link a scene heading this way and every passage under it knows its scene.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                Divider()
                ForEach(scene.shots) { shot in
                    Toggle(isOn: linked(.init(sceneID: scene.id, shotID: shot.id))) {
                        HStack(spacing: 10) {
                            Group {
                                if let url = movies[shot.id] { PhotoView(url: url, fill: true) } else {
                                    Rectangle().strokeBorder(.secondary, style: .init(lineWidth: 1, dash: [3]))
                                }
                            }.frame(width: 80, height: 45).clipped()
                            Text(shot.name)
                        }
                    }
                }
            }.toggleStyle(.checkbox).frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// These have no row among the shots, so without their own they could never be unticked.
    private var gone: some View {
        VStack(alignment: .leading, spacing: 6) {
            Divider()
            Text("Linked, but missing from the film. Untick to remove the link.")
                .font(.caption).foregroundStyle(InstantPrint.attentionText)
            ForEach(missing, id: \.self) { target in
                let scene = project.scenes.first { $0.id == target.sceneID }
                Toggle(scene.map { "Missing shot in \($0.name)" } ?? "Missing scene", isOn: linked(target))
            }
        }.toggleStyle(.checkbox)
    }

    private func linked(_ target: ScreenplayLinks.Target) -> Binding<Bool> {
        Binding(get: { targets.contains(target) }, set: { on in
            if on { targets.insert(target) } else { targets.remove(target) }
        })
    }

    private var summary: String {
        let shots = targets.count { $0.shotID != nil }
        let scenes = targets.count - shots
        return [
            scenes == 0 ? nil : scenes == 1 ? "1 whole scene" : "\(scenes) whole scenes",
            shots == 0 ? nil : shots == 1 ? "1 shot" : "\(shots) shots",
        ].compactMap(\.self).joined(separator: " and ")
    }
}
