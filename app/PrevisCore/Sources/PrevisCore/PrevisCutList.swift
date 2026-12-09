import Foundation

public struct PrevisCut: Codable, Sendable, Equatable {
    public var shotID: ShotID
    public var startFrame: Int
    public var endFrame: Int // exclusive

    public init(shotID: ShotID, startFrame: Int, endFrame: Int) {
        self.shotID = shotID
        self.startFrame = startFrame
        self.endFrame = endFrame
    }
}

/// One 24 fps edit, in scene shot order. Playback and export use the same half-open frame ranges.
public struct PrevisCutList: Codable, Sendable, Equatable {
    public var frameRate: Int
    public var cuts: [PrevisCut]

    public var frameCount: Int {
        cuts.last?.endFrame ?? 0
    }

    public init(frameRate: Int, cuts: [PrevisCut] = []) {
        self.frameRate = frameRate
        self.cuts = cuts
    }

    public init(scene: PrevisScene) throws {
        var start = 0
        let cuts = try scene.shots.map { shot in
            let (end, overflow) = start.addingReportingOverflow(shot.editFrames)
            guard !overflow, shot.hasValidEditLength else {
                throw ShotsError.invalid([ShotsProblem(
                    severity: .error, message: "Choose an edit length within the frames of “\(shot.name)”.",
                    sceneID: scene.id, shotID: shot.id
                )])
            }
            defer { start = end }
            return PrevisCut(shotID: shot.id, startFrame: start, endFrame: end)
        }
        self.init(frameRate: FrameGrid.fps, cuts: cuts)
    }

    public func cut(at frame: Int) -> PrevisCut? {
        cuts.first { $0.startFrame <= frame && frame < $0.endFrame }
    }
}
