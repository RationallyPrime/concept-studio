import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI

struct ProductionHome: View {
    let session: StudioSession
    @State private var newest: ResultPrint?
    @State private var chosenMovies: [ShotID: URL] = [:]
    @State private var frames: [ShotID: CGImage] = [:]

    private struct ResultPrint {
        let scene: PrevisScene
        let shot: Shot
        let url: URL
        let modified: Date
    }

    var body: some View {
        if let project = session.production {
            ScrollView {
                VStack(alignment: .leading, spacing: 22) {
                    Text(project.name).font(InstantPrint.display(size: 30)).accessibilityAddTraits(.isHeader)
                    Text("Pick up where you left off.").foregroundStyle(StudioStyle.supportingText)
                    if let scene = currentScene(in: project) {
                        if let newest {
                            PrintPanel(padding: 8) {
                                VStack(alignment: .leading, spacing: 8) {
                                    TrainingTargetPreview(url: newest.url, fill: true)
                                        .frame(maxWidth: .infinity).frame(height: 196).clipped()
                                    Button("\(newest.scene.name) · \(newest.shot.name)") {
                                        session.openScene(newest.scene.id, shotID: newest.shot.id)
                                    }
                                    .buttonStyle(.plain).font(.headline)
                                }
                            }
                        }
                        waiting(project, scene: scene)
                        Divider()
                        storyboard(scene, in: project)
                        Divider()
                        scenes(project)
                    } else {
                        StudioSection(title: "Start this production") {
                            Button("Set up Cast & World", systemImage: "person.2") { session.selectCast() }
                            Text("People, outfits, items, places and styles are shared by all scenes in this project.")
                                .foregroundStyle(StudioStyle.supportingText)
                            Button("Start a scene", systemImage: "film.stack") { session.showingNewScene = true }
                        }
                    }
                    LegacyCockpitMedia(project: project)
                }
                .padding(28).frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .background(InstantPrint.ground)
            .onChange(of: project.scenes, initial: true) { _, _ in loadPrints(project) }
            .onChange(of: session.compute.jobs.records) { _, _ in loadPrints(project) }
        }
    }

    private func currentScene(in project: ProductionProject) -> PrevisScene? {
        project.scenes.first { $0.id == session.selectedSceneID } ?? project.scenes.first
    }

    private func waiting(_ project: ProductionProject, scene: PrevisScene) -> some View {
        StudioSection(title: "Waiting on you") {
            if project.assets.isEmpty {
                Button("Add the first member of Cast & World") { session.selectCast() }
            }
            if let shot = scene.shots.first(where: { $0.prompt == nil }) {
                Button("Plan \(shot.name) in \(scene.name)") { session.openScene(scene.id, shotID: shot.id) }
            } else {
                Button("Continue planning \(scene.name)") { session.openScene(scene.id) }
            }
        }
    }

    private func storyboard(_ scene: PrevisScene, in project: ProductionProject) -> some View {
        StudioSection(title: "\(scene.name) · storyboard") {
            if scene.shots.isEmpty {
                Button("Plan the first shot") { session.openScene(scene.id) }
            } else {
                ScrollView(.horizontal) {
                    LazyHStack(alignment: .top, spacing: 12) {
                        ForEach(scene.shots) { shot in
                            Button { session.openScene(scene.id, shotID: shot.id) } label: {
                                storyboardPrint(shot, picture: frames[shot.id], chosen: chosenMovies[shot.id])
                            }
                            .buttonStyle(.plain).accessibilityLabel("Open \(shot.name)")
                        }
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .task(id: scene) {
            frames.removeAll()
            guard let catalog = try? ContentCatalog.bundled() else { return }
            await StoryboardFrames.draw(
                scene,
                catalog: catalog,
                plateFolder: PlateImages.folder(inProject: project.directory)
            ) {
                frames[$0] = $1
            }
        }
    }

    private func storyboardPrint(_ shot: Shot, picture: CGImage?, chosen: URL?) -> some View {
        PrintPanel(padding: 6) {
            VStack(alignment: .leading, spacing: 4) {
                Group {
                    if let chosen { PhotoView(url: chosen) } else if let picture {
                        Image(decorative: picture, scale: 1).resizable().scaledToFit()
                    } else { Image(systemName: "film").foregroundStyle(InstantPrint.inkSecondary) }
                }
                .frame(width: 142, height: 90).background(InstantPrint.chip)
                Text(shot.name).font(.callout.bold()).foregroundStyle(InstantPrint.ink)
                    .lineLimit(2).padding(.vertical, 4)
            }
        }
        .frame(width: 154)
    }

    private func scenes(_ project: ProductionProject) -> some View {
        StudioSection(title: "Scenes in \(project.name)") {
            ForEach(project.scenes) { scene in
                Button {
                    session.openScene(scene.id)
                } label: {
                    HStack {
                        Text(scene.name).lineLimit(2)
                        Spacer()
                        Text("\(scene.shots.count) \(scene.shots.count == 1 ? "shot" : "shots")")
                            .foregroundStyle(StudioStyle.supportingText).monospacedDigit()
                        Image(systemName: "chevron.right").font(.caption)
                    }.contentShape(Rectangle()).padding(.vertical, 4)
                }
                .buttonStyle(.plain)
            }
        }
    }

    private func loadPrints(_ project: ProductionProject) {
        newest = Self.latestResult(in: project)
        chosenMovies = [:]
        guard let scene = currentScene(in: project) else { return }
        do {
            let edit = try project.edit(for: scene.id)
            chosenMovies = try project.chosenMovies(for: scene.id, edit: edit)
        } catch { session.errorMessage = StudioSession.describe(error) }
    }

    private static func latestResult(in project: ProductionProject) -> ResultPrint? {
        var latest: ResultPrint?
        for scene in project.scenes {
            for shot in scene.shots {
                for take in (try? project.takes(sceneID: scene.id, shotID: shot.id)) ?? [] {
                    guard take.execution.state == .done, let output = take.playableOutput,
                          latest.map({ $0.modified < output.downloadedAt }) ?? true,
                          let url = try? project.reviewMovieURL(
                              output,
                              sceneID: scene.id,
                              shotID: shot.id,
                              takeID: take.id
                          )
                    else { continue }
                    latest = ResultPrint(scene: scene, shot: shot, url: url, modified: output.downloadedAt)
                }
                for result in shot.results {
                    guard let url = ReferenceAssetCatalog.safeRelativeURL(result.path, base: project.directory),
                          Sources.mediaSuffixes.contains(Sources.suffix(of: url.lastPathComponent).lowercased()),
                          let values = try? url.resourceValues(forKeys: [
                              .isRegularFileKey,
                              .contentModificationDateKey,
                          ]),
                          values.isRegularFile == true, let modified = values.contentModificationDate,
                          latest.map({ $0.modified < modified }) ?? true else { continue }
                    latest = ResultPrint(scene: scene, shot: shot, url: url, modified: modified)
                }
            }
        }
        return latest
    }
}
