import ConceptCore
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// What a new scene starts with. In a new film, the shape and style become the film's own.
struct SceneStart: Equatable {
    var shape: ShotAspect?
    var style: ShotStyle?
    /// The scene whose cast it takes over.
    var castFrom: SceneID?
}

extension ProductionProject {
    static let sceneStyleFile = "style.json"

    /// The style new shots in a scene start with: the scene's, or else the film's.
    func style(for scene: SceneID) -> ShotStyle {
        sceneStyle(scene) ?? chosenStyle ?? .photorealistic
    }

    /// Nil when the scene has the film's style.
    func sceneStyle(_ scene: SceneID) -> ShotStyle? {
        try? JSONDecoder().decode(ShotStyle.self, from: Data(contentsOf: sceneStyleURL(scene)))
    }

    /// Choosing the film's own style lets the scene follow the film again.
    func saveSceneStyle(_ style: ShotStyle, for scene: SceneID) throws {
        try requireWritableScene(scene)
        let url = sceneStyleURL(scene)
        if style != chosenStyle ?? .photorealistic {
            try AtomicFile.write(JSONEncoder().encode(style), to: url)
        } else if FileManager.default.fileExists(atPath: url.path) {
            try FileManager.default.removeItem(at: url)
        }
    }

    private func sceneStyleURL(_ scene: SceneID) -> URL {
        shotsURL(for: scene).deletingLastPathComponent().appendingPathComponent(Self.sceneStyleFile)
    }

    mutating func createScene(named name: String, start: SceneStart, asFilm: Bool) throws -> PrevisScene {
        let source = scenes.first { $0.id == start.castFrom }
        return try createScene(
            named: name, cast: source.map(castToReuse) ?? [], style: asFilm ? nil : start.style
        )
    }
}

extension ProductionProject {
    /// Every scene with a cast to hand on, and who and what is in it.
    func reusableCasts() -> [SceneID: String] {
        Dictionary(uniqueKeysWithValues: scenes.compactMap { scene in
            let names = castToReuse(from: scene).compactMap { member in
                assets.first { $0.slug == member.slug }?.title
            }
            return names.isEmpty ? nil : (scene.id, names.formatted(.list(type: .and)))
        })
    }
}

extension StudioSession {
    func saveFilmDefaults(shape: ShotAspect? = nil, style: ShotStyle? = nil) {
        do {
            try production?.saveDefaults(shape: shape, style: style)
            guard let production else { return }
            for open in sceneStores.values {
                open.defaultCanvas = production.defaultShape.startingCanvas
            }
        } catch { errorMessage = Self.describe(error) }
    }
}

/// The new-scene sheet's choices. A new film picks its shape and style; a film with scenes can hand on a cast.
struct SceneStartFields: View {
    /// Nil for a film that is about to be made.
    let project: ProductionProject?
    let casts: [SceneID: String]
    @Binding var start: SceneStart

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 18) {
            if let project {
                if !casts.isEmpty {
                    Picker("Cast", selection: $start.castFrom) {
                        Text("Choose later").tag(SceneID?.none)
                        ForEach(project.scenes.filter { casts[$0.id] != nil }) { scene in
                            Text("Same as \(scene.name)").tag(SceneID?.some(scene.id))
                        }
                    }
                }
                Picker("Style", selection: $start.style) {
                    Text("As the film, \((project.chosenStyle ?? .photorealistic).rawValue)").tag(ShotStyle?.none)
                    ForEach(ShotStyle.allCases.filter { $0 != project.chosenStyle ?? .photorealistic }, id: \.self) {
                        Text($0.rawValue).tag(ShotStyle?.some($0))
                    }
                }
            } else {
                ShapePicker(shape: Binding(get: { start.shape ?? .portrait }, set: { start.shape = $0 }))
                Picker("Style", selection: Binding(
                    get: { start.style ?? .photorealistic }, set: { start.style = $0 }
                )) {
                    ForEach(ShotStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
                }
            }
        }
        .fixedSize()
        if let id = start.castFrom, let names = casts[id] {
            Text(names).font(.callout).foregroundStyle(StudioStyle.supportingText).lineLimit(1)
        }
    }
}

struct ShapePicker: View {
    @Binding var shape: ShotAspect

    var body: some View {
        Picker("Shape", selection: $shape) {
            ForEach(ShotAspect.choices, id: \.self) { Text($0.rawValue).tag($0) }
        }
    }
}

/// The film's shape and style, on its production page.
struct FilmDefaultsRow: View {
    let session: StudioSession
    let project: ProductionProject

    var body: some View {
        HStack(spacing: 14) {
            Text("New shots start with").foregroundStyle(StudioStyle.supportingText)
            ShapePicker(shape: Binding(
                get: { project.defaultShape }, set: { session.saveFilmDefaults(shape: $0) }
            ))
            Picker("Style", selection: Binding(
                get: { project.chosenStyle ?? .photorealistic }, set: { session.saveFilmDefaults(style: $0) }
            )) {
                ForEach(ShotStyle.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
        }
        .font(.system(size: 13)).fixedSize().disabled(!project.isWritable)
        .help("Shots you have already set up keep their own shape and style.")
    }
}

/// Makes the style of the shot in front of you the one its scene's new shots start with.
struct SceneStyleLink: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: SceneID
    let style: ShotStyle?
    /// The scene's style is a file, which nothing observes.
    @State private var saved = 0

    var body: some View {
        if let style, saved >= 0, style != project.style(for: scene) {
            Button("Use for new shots in this scene") {
                do {
                    try project.saveSceneStyle(style, for: scene)
                    saved += 1
                } catch { session.errorMessage = StudioSession.describe(error) }
            }
            .buttonStyle(.link).controlSize(.small).disabled(!project.isSceneWritable(scene))
        }
    }
}
