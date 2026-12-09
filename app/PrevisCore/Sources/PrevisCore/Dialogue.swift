import Foundation

/// An immutable recording copied into the project's scratch audio directory.
public struct ScratchRecording: Codable, Sendable, Equatable {
    public var fileName: String
    public var duration: Double
    public var peaks: [Double]

    public init(fileName: String, duration: Double, peaks: [Double] = []) {
        self.fileName = fileName
        self.duration = duration
        self.peaks = peaks
    }

    public var isValid: Bool {
        let parts = fileName.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].hasPrefix("scratch_"), ["wav", "m4a"].contains(parts[1]) else { return false }
        let id = parts[0].dropFirst("scratch_".count)
        return id.count == 12 && id.allSatisfy { $0.isASCII && $0.isHexDigit }
            && duration.isFinite && duration > 0 && peaks.allSatisfy { (0 ... 1).contains($0) }
    }
}

public struct DialogueLine: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var speakerID: EntityID?
    public var startFrame: Int
    public var text: String
    public var recording: ScratchRecording?

    public init(
        id: String,
        speakerID: EntityID? = nil,
        startFrame: Int,
        text: String,
        recording: ScratchRecording? = nil
    ) {
        self.id = id
        self.speakerID = speakerID
        self.startFrame = startFrame
        self.text = text
        self.recording = recording
    }
}

public extension Shot {
    var audioClips: [(recording: ScratchRecording, startFrame: Int)] {
        let mix: [(ScratchRecording, Int)] = scratchAudio.map { [($0, 0)] } ?? []
        return mix + dialogue.compactMap { line in
            line.recording.map { ($0, line.startFrame) }
        }
    }
}

public extension ShotsValidation {
    static func dialogueProblems(for shot: Shot, in scene: PrevisScene) -> [ShotsProblem] {
        let label = "Shot \"\(shot.name)\""
        let entityIDs = Set(scene.entities.map(\.id))
        func issue(_ severity: ShotsProblem.Severity, _ message: String) -> ShotsProblem {
            ShotsProblem(severity: severity, message: message, sceneID: scene.id, shotID: shot.id)
        }
        var out: [ShotsProblem] = []
        var ids: Set<String> = []
        let hasLeadingCut = scene.shots.first?.id != shot.id
        for (index, line) in shot.dialogue.enumerated() {
            let name = "Dialogue line \(index + 1) in \(label)"
            if !ids.insert(line.id).inserted || line.id.isEmpty || line.startFrame < 0 {
                out.append(issue(.error, "\(name) needs a unique ID and a non-negative start frame."))
            }
            if let speaker = line.speakerID, !entityIDs.contains(speaker) {
                out.append(issue(.error, "\(name) names a speaker outside the scene."))
            }
            let end = FrameGrid.time(ofFrame: line.startFrame) + (line.recording?.duration ?? 0)
            if line.startFrame >= shot.frameCount || end > FrameGrid.time(ofFrame: shot.frameCount) {
                out.append(issue(.warning, "\(name) runs past the end of the shot."))
            }
            if (line.startFrame == 0 && hasLeadingCut) || line.startFrame == shot.editFrames
                || (line.startFrame < shot.editFrames && end > FrameGrid.time(ofFrame: shot.editFrames)) {
                out.append(issue(.warning, "\(name) sits on a scene cut."))
            }
        }
        if shot.audioClips.contains(where: { !$0.recording.isValid }) {
            out.append(issue(.error, "\(label) has an invalid scratch recording."))
        }
        if let scratch = shot.scratchAudio, scratch.duration > FrameGrid.time(ofFrame: shot.frameCount) {
            out.append(issue(.warning, "\(label)'s scratch recording runs past the end of the shot."))
        }
        return out
    }
}
