import PrevisCore
import SwiftUI

/// P3 exposes the scene's persisted choice and placement order. Trimming and export belong to P4.
struct ProductionEditView: View {
    let session: StudioSession
    @State private var edit = SceneEdit()
    @State private var movies: [ShotID: URL] = [:]

    var body: some View {
        if let project = session.production, let scene = session.sceneShots?.currentScene {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    Text(scene.name).font(InstantPrint.display(size: 28))
                    if edit.placements.isEmpty {
                        Text("Choose a take on its Shot page, then add the shot to this scene.")
                    } else {
                        Text("In the scene").font(.headline)
                        ForEach(edit.placements, id: \.placementID) { placement in
                            if let shot = scene.shots.first(where: { $0.id == placement.shotID }) {
                                card(shot, sceneID: scene.id)
                            }
                        }
                    }
                    let unplaced = scene.shots.filter { shot in !edit.placements.contains { $0.shotID == shot.id } }
                    if !unplaced.isEmpty {
                        Text("Available shots").font(.headline)
                        ForEach(unplaced) { card($0, sceneID: scene.id) }
                    }
                }.padding(24).frame(maxWidth: .infinity, alignment: .leading)
            }.foregroundStyle(InstantPrint.frameItem).background(InstantPrint.frame)
                .task(id: scene.id) {
                    do {
                        edit = try project.edit(for: scene.id)
                        movies = try project.chosenMovies(for: scene.id, edit: edit)
                    } catch { session.errorMessage = StudioSession.describe(error) }
                }
        }
    }

    private func card(_ shot: Shot, sceneID: String) -> some View {
        Button { session.openScene(sceneID, shotID: shot.id) } label: {
            HStack {
                if let movie = movies[shot.id] {
                    PhotoView(url: movie).frame(width: 112, height: 72)
                } else { Image(systemName: "film").frame(width: 112, height: 72) }
                VStack(alignment: .leading) {
                    Text(shot.name).font(.headline)
                    Text(movies[shot.id] == nil ? "Storyboard" : "Chosen take")
                }
            }
        }.buttonStyle(.plain)
    }
}

extension ProductionProject {
    func chosenMovies(for sceneID: String, edit: SceneEdit) throws -> [ShotID: URL] {
        var movies: [ShotID: URL] = [:]
        for (shot, value) in edit.chosenTakeByShot {
            guard let id = UUID(uuidString: value)
            else { throw StudioError.message("Restore the chosen take receipt.") }
            let record = try take(sceneID: sceneID, shotID: shot, id: id)
            if let output = record.playableOutput {
                movies[shot] = try reviewMovieURL(output, sceneID: sceneID, shotID: shot, takeID: id)
            }
        }
        return movies
    }
}
