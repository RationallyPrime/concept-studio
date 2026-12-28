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
    var controlInput: TakeInput? {
        inputs.first { $0.slot == H3CockpitGraph.Branch.controlVideo.rawValue }
    }

    /// The moving blocking guide this take was sent.
    var sentGuide: BlockingGuide? {
        guard request.solar == nil, let input = controlInput,
              input.role != RestyleSource.edgeRole else { return nil }
        return input.sourceID?.hasSuffix("/control/layout.mp4") == true ? .layout : .pose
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

    /// Each text that was encoded on its own. A line is spoken inside one of them.
    private var submittedTexts: [String] {
        let resolved = execution.submittedBeatPrompts
        if !resolved.isEmpty { return resolved }
        if let prompt = execution.submittedPrompt { return [prompt] }
        return execution.submittedAt == nil ? [] : request.beats.map(\.text)
    }

    private func reach(ofLine line: String) -> String? {
        let texts = submittedTexts
        guard !texts.isEmpty else { return "this take has no saved record of the prompt sent." }
        return texts.contains { Self.holds(line, in: $0) }
            ? "the whole line is in the prompt sent." : "this exact line is not in the prompt sent."
    }

    /// Whole words in order, whatever the line breaks. “No” is not in “Nobody”.
    private static func holds(_ line: String, in text: String) -> Bool {
        func spaced(_ text: String) -> String {
            text.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        func isWord(_ character: Character?) -> Bool {
            character.map { $0.isLetter || $0.isNumber } ?? false
        }
        // An apostrophe continues a word only with a letter beyond it. Otherwise it is a closing quote.
        func continues(_ next: some Collection<Character>) -> Bool {
            let apostrophe = next.first.map { "'’".contains($0) } ?? false
            return isWord(apostrophe ? next.dropFirst().first : next.first)
        }
        let line = spaced(line), text = spaced(text)
        guard !line.isEmpty else { return false }
        var rest = text.startIndex ..< text.endIndex
        while let found = text.range(of: line, range: rest) {
            let startsInside = isWord(line.first) && continues(text[..<found.lowerBound].reversed())
            let endsInside = isWord(line.last) && continues(text[found.upperBound...])
            if !startsInside, !endsInside { return true }
            rest = text.index(after: found.lowerBound) ..< text.endIndex
        }
        return false
    }

    private func reach(ofMovement cue: TakeCue) -> String {
        if request.solar != nil { return "the full Blockout movie was sent." }
        if controlInput?.role == RestyleSource.edgeRole {
            return "the guide follows edges in the chosen take."
        }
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
