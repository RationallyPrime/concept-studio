import Foundation
import PrevisCore
import ShotsMedia

extension Shot {
    /// With a guide, each movement also records whether that guide draws it at that frame.
    func cues(
        in scene: PrevisScene, sending guide: BlockingGuide?, drawnFrom staged: PrevisScene, catalog: ContentCatalog
    ) throws -> [TakeCue] {
        guard let guide else { return cues(in: scene) }
        let evaluator = try ShotEvaluator(scene: staged, shotID: id, catalog: catalog)
        return try cues(in: scene) { try evaluator.guide(guide, shows: $0, at: $1) }
    }
}

extension TakeRecord {
    /// The moving blocking guide this take was sent.
    var sentGuide: BlockingGuide? {
        inputs.first { $0.slot == H3CockpitGraph.Branch.controlVideo.rawValue }.map {
            $0.sourceID?.hasSuffix("/control/layout.mp4") == true ? .layout : .pose
        }
    }

    /// What of a Blockout moment was in the files and words sent. It says nothing about what the model did with them.
    func reach(of cue: TakeCue) -> String? {
        switch cue.source {
        case nil: nil
        case .guide: "a frame saved in Blockout. No picture was sent for it."
        case .line: cue.line.flatMap(reach(ofLine:))
        case .arrival, .departure, .camera: reach(ofMovement: cue)
        }
    }

    private func reach(ofLine line: String) -> String? {
        func words(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        guard let submittedPrompt else { return "this take has no saved record of the prompt sent." }
        return words(submittedPrompt).contains(words(line))
            ? "the whole line is in the prompt sent." : "this exact line is not in the prompt sent."
    }

    private func reach(ofMovement cue: TakeCue) -> String {
        guard let guide = sentGuide else {
            return "no moving guide was sent. Only the prompt could describe it."
        }
        let name = guide == .pose ? "pose guide" : "layout boxes"
        guard let drawn = cue.drawn else {
            return "\(name) sent. What it drew at this frame was not recorded."
        }
        guard drawn else {
            return cue.source == .camera
                ? "nobody is drawn in the \(name) sent at this frame, so nothing there shows the camera."
                : "not drawn in the \(name) sent at this frame."
        }
        if cue.source == .camera { return "this camera is in the \(name) sent." }
        return guide == .pose
            ? "drawn in the pose guide sent. The guide shows bodies, not props."
            : "drawn in the layout boxes sent. Boxes show place and size, not the pose."
    }
}
