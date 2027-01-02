import AppKit
import CoreMedia
import PrevisCore
import ShotsMedia
import SwiftUI

@MainActor
extension ProductionProject {
    /// One panel per placement: the first picture it plays, or the board Edit shows while its take is missing.
    func storyboard(
        of cut: SceneCut, scene: PrevisScene, edit: SceneEdit, catalog: ContentCatalog, plateFolder: URL?
    ) async throws -> StoryboardDocument {
        var boards: [UUID: SceneBoard] = [:]
        let missing = cut.placements.filter { $0.url == nil }.map { ($0.id, $0.inFrame) }
        await SceneBoards.draw(
            Dictionary(missing, uniquingKeysWith: { $1 }), project: self, scene: scene, edit: edit,
            catalog: catalog, plateFolder: plateFolder
        ) { boards[$0] = $1 }
        let names = Dictionary(scene.entities.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        let shots = Dictionary(scene.shots.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let shotIDs = Dictionary(edit.placements.map { ($0.placementID, $0.shotID) }, uniquingKeysWith: { $1 })
        var panels: [StoryboardDocument.Panel] = []
        for item in cut.placements {
            try Task.checkCancellation()
            let frames = EditorialReviewRevision.timelineRange(of: item)
            var panel = StoryboardDocument.Panel(name: item.name, start: frames.lowerBound, length: frames.count)
            if let url = item.url {
                do {
                    let picture = try await MediaEditor.frame(url: url, at: item.range.start, pixels: 1280).image
                    panel.picture = item.framed(picture, in: cut)
                } catch {
                    try Task.checkCancellation()
                    panel.stand = "the take’s picture could not be read"
                }
            } else if let board = boards[item.id] {
                panel.picture = board.image
                panel.stand = board.file == nil ? "blocking" : "opening picture"
            } else {
                panel.stand = "no picture yet"
            }
            if let shot = shotIDs[item.id].flatMap({ shots[$0] }) {
                // Setup's own fields come first. Blockout's notes are what a shot has before anyone opens Setup.
                let plan = try? plan(sceneID: scene.id, shot: shot, scene: scene)
                func field(_ input: String) -> String? {
                    plan?.controls[H3CockpitFieldAddress(node: "35", input: input).fieldID]?.stringValue
                }
                panel.action = plan.flatMap { $0.hasShotText(for: shot) ? $0.shotText(for: shot) : nil }
                    ?? shot.notes.description
                panel.sound = field("soundscape") ?? shot.notes.sound
                panel.music = field("music") ?? shot.notes.music
                panel.lines = shot.dialogue.filter { item.plays(shotFrame: $0.startFrame) }.map {
                    ($0.speakerID.flatMap { names[$0] } ?? "Voice", $0.text)
                }
            }
            panels.append(panel)
        }
        return StoryboardDocument(
            title: scene.name, production: name, panels: panels, aspect: cut.size.width / cut.size.height
        )
    }
}

private extension SceneCut.Placement {
    /// Whether the placement plays this 24 fps frame of the shot, whatever rate its take was delivered at.
    func plays(shotFrame: Int) -> Bool {
        guard let first = frameTimes.first, frameTimes.indices.contains(outFrameExclusive) else {
            return inFrame <= shotFrame && shotFrame < outFrameExclusive
        }
        // Files may round their frame times to the millisecond.
        let time = FrameGrid.time(ofFrame: shotFrame) + 0.001
        return (frameTimes[inFrame] - first).seconds <= time && time < (frameTimes[outFrameExclusive] - first).seconds
    }
}

extension SceneCut.Placement {
    /// What the cut shows of a picture from this placement's movie.
    func framed(_ picture: CGImage, in cut: SceneCut) -> CGImage {
        crop.flatMap { picture.filling(frame ?? cut.size, with: $0) } ?? picture
    }
}

private extension CGImage {
    /// What the cut shows of a cropped take. The crop fills the frame, so its longer side runs over the edge.
    func filling(_ frame: CGSize, with crop: SceneCrop) -> CGImage? {
        guard crop.isValid, !crop.isIdentity else { return self }
        let area = CGRect(
            x: crop.x * Double(width), y: crop.y * Double(height),
            width: crop.width * Double(width), height: crop.height * Double(height)
        )
        let scale = min(area.width / frame.width, area.height / frame.height)
        let shown = CGSize(width: frame.width * scale, height: frame.height * scale)
        return cropping(to: CGRect(
            x: area.midX - shown.width / 2, y: area.midY - shown.height / 2, width: shown.width, height: shown.height
        ).integral)
    }
}

/// Saves the cut as a PDF of boards. It needs no takes, no account and no rental.
struct SceneStoryboardButton: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let edit: SceneEdit?
    let cut: SceneCut?
    let didSave: (URL) -> Void
    @State private var writing: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            Button(writing == nil ? "Save storyboard…" : "Drawing the storyboard…") { save() }
                .disabled(writing != nil || edit == nil || cut?.placements.isEmpty != false)
            Text("A PDF of the cut to print or send. Shots without a take show their blocking.")
                .font(.caption).foregroundStyle(InstantPrint.frameMuted)
                .fixedSize(horizontal: false, vertical: true)
        }
        .onDisappear { writing?.cancel() }
    }

    private func save() {
        guard let edit, let cut, let store = session.sceneShots else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.nameFieldStringValue = "\(scene.name) storyboard.pdf"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        writing = Task {
            defer { writing = nil }
            do {
                let document = try await project.storyboard(
                    of: cut, scene: scene, edit: edit, catalog: store.catalog, plateFolder: store.plateFolder
                )
                try document.pdf().write(to: url, options: .atomic)
                didSave(url)
            } catch {
                if !Task.isCancelled { session.show(error) }
            }
        }
    }
}
