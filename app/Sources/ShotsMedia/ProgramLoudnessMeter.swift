import Foundation

/// BS.1770 stereo integrated loudness: 400 ms K-weighted energy blocks, stepped by 100 ms.
/// Only the per-block energies survive decoding, so gating after gain does not need another decode.
struct ProgramLoudnessMeter {
    private var leftFilter = KWeighting()
    private var rightFilter = KWeighting()
    private var peak = 0.0
    private var hopFrames = 0
    private var hopEnergy = 0.0
    private var hops = [Double]()
    private var blockEnergies = [Double]()
    private static let hopSize = Int(ScenePCM.rate) / 10

    mutating func add(left: Double, right: Double) {
        peak = max(peak, abs(left), abs(right))
        let leftK = leftFilter.filter(left)
        let rightK = rightFilter.filter(right)
        hopEnergy += leftK * leftK + rightK * rightK
        hopFrames += 1
        if hopFrames == Self.hopSize {
            hops.append(hopEnergy)
            if hops.count == 4 {
                blockEnergies.append(hops.reduce(0, +) / Double(Self.hopSize * 4))
                hops.removeFirst()
            }
            hopFrames = 0
            hopEnergy = 0
        }
    }

    mutating func addSilence(frames: Int64) throws {
        var remaining = frames
        while remaining > 0 {
            try Task.checkCancellation()
            let batch = min(remaining, Int64(ScenePCM.rate))
            for _ in 0 ..< batch {
                add(left: 0, right: 0)
            }
            remaining -= batch
        }
    }

    func result(target: LoudnessTarget) -> SceneLoudness {
        let before = integrated(gainDB: 0)
        let peakDB = peak > 0 ? 20 * log10(peak) : nil
        var gain = 0.0
        if let wanted = target.lufs, let peakDB {
            gain = min(before.map { wanted - $0 } ?? 0, -1 - peakDB)
        }
        return SceneLoudness(
            beforeLUFS: before, afterLUFS: gain == 0 ? before : integrated(gainDB: gain),
            beforePeakDB: peakDB, afterPeakDB: peakDB.map { $0 + gain }, gainDB: gain
        )
    }

    private func integrated(gainDB: Double) -> Double? {
        // Convert the absolute gate (−70 LUFS) back to input energy. The relative gate is −10 LU.
        let absolute = pow(10, (-70 + 0.691 - gainDB) / 10)
        let aboveAbsolute = blockEnergies.filter { $0 > absolute }
        guard !aboveAbsolute.isEmpty else { return nil }
        let relative = aboveAbsolute.reduce(0, +) / Double(aboveAbsolute.count) / 10
        let gated = aboveAbsolute.filter { $0 > relative }
        return -0.691 + 10 * log10(gated.reduce(0, +) / Double(gated.count)) + gainDB
    }
}

/// ITU-R BS.1770 48 kHz high shelf followed by the RLB high-pass stage, in direct form II transposed.
private struct KWeighting {
    private var shelf1 = 0.0
    private var shelf2 = 0.0
    private var high1 = 0.0
    private var high2 = 0.0

    mutating func filter(_ input: Double) -> Double {
        let shelf = 1.53512485958697 * input + shelf1
        shelf1 = -2.69169618940638 * input + 1.69065929318241 * shelf + shelf2
        shelf2 = 1.19839281085285 * input - 0.73248077421585 * shelf
        let high = shelf + high1
        high1 = -2 * shelf + 1.99004745483398 * high + high2
        high2 = shelf - 0.99007225036621 * high
        return high
    }
}
