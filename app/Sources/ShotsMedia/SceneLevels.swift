import CoreMedia
import Foundation

/// The gain of every stretch of a cut on the export's sample clock. The meter and the encoder share it, so a
/// film is measured with the levels it is written with.
struct SceneLevels: Sendable {
    private struct Step {
        /// The first sample after this stretch.
        let end: Int64
        let gain: Float
    }

    private let steps: [Step]

    /// `gainDB` applies to the whole movie, on top of each placement's own.
    init(_ cut: SceneCut, gainDB: Double = 0) {
        steps = cut.placements.map { placement in
            let end = (placement.offset + placement.duration)
                .convertScale(ScenePCM.rate, method: .roundHalfAwayFromZero).value
            return Step(end: end, gain: Float(pow(10, (placement.gainDB + gainDB) / 20)))
        }
    }

    var isUnity: Bool {
        steps.allSatisfy { $0.gain == 1 }
    }

    /// `samples` is interleaved stereo whose first frame plays at `start`. Sound past the end keeps the last gain.
    func scale(_ samples: inout [Float], from start: Int64) {
        guard let last = steps.last else { return }
        var frame = 0
        let count = samples.count / 2
        while frame < count {
            let position = start + Int64(frame)
            let step = steps.first { position < $0.end } ?? last
            let end = position < step.end ? Int(min(Int64(count), step.end - start)) : count
            for index in frame * 2 ..< end * 2 {
                samples[index] *= step.gain
            }
            frame = end
        }
    }
}
