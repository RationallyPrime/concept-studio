import PrevisCore
import ShotsMedia

extension ShotVideoReference.Use {
    var title: String {
        switch self {
        case .movement: "Guide the movement"
        case .edit: "Edit this clip"
        case .continuation: "Continue from its end"
        }
    }
}

extension ShotVideoReference {
    /// The labels in the prompt, and how much of the clip this take sends.
    var summary: String {
        var lines = ["Sent as \(label)."]
        if let sourceFrames {
            let seconds = (Double(sourceFrames) / Double(FrameGrid.fps))
                .formatted(.number.precision(.fractionLength(1)))
            lines[0] += " \(seconds) s, \(sourceFrames) frames."
            if let sentFrames, sentFrames < sourceFrames {
                lines.append("Only \(sentFrames) of them are sent.")
            } else if let sentFrames, sentFrames > sourceFrames {
                lines.append("Its last frame is held for \(sentFrames - sourceFrames) more to fit H3’s frame lengths.")
            }
        }
        if !soundReference.isEmpty {
            lines.append("Its sound is a reference as \(soundReference.joined(separator: " ")). "
                + "The original track is not reused.")
        }
        return lines.joined(separator: " ")
    }
}
