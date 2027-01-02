import AVFoundation
import Foundation

/// The sound of a cut as it plays, small enough to send to a model that listens.
public enum SceneSoundtrack {
    /// Speech and effects stay clear at this rate, and it is what the labs listen at.
    public static let rate = 16000
    /// 48 kHz holds exactly three frames for each one kept.
    private static let step = Int(ScenePCM.rate) / rate

    /// Mono 16-bit samples with the placements' levels, as long as the cut. Nil when nothing in it has sound.
    public static func mono(_ cut: SceneCut) async throws -> Data? {
        let composition = try await SceneMovie.composition(cut)
        return try await withTaskExecutorPreference(SceneReadExecutor.shared) {
            let tracks = try await composition.loadTracks(withMediaType: .audio)
            guard !tracks.isEmpty else { return nil }
            let duration = try await composition.load(.duration)
            var pcm = Data(), sum: Float = 0, held = 0
            func add(_ value: Float) {
                sum += value
                held += 1
                guard held == step else { return }
                let level = Int16(max(-1, min(1, sum / Float(step))) * Float(Int16.max))
                withUnsafeBytes(of: level.littleEndian) { pcm.append(contentsOf: $0) }
                (sum, held) = (0, 0)
            }
            try ScenePCM.read(composition, tracks: tracks, duration: duration, levels: SceneLevels(cut)) { frames in
                for _ in 0 ..< max(0, frames) {
                    add(0)
                }
            } sound: { samples in
                for index in stride(from: samples.startIndex, to: samples.endIndex, by: 2) {
                    add((samples[index] + samples[index + 1]) / 2)
                }
            }
            return pcm
        }
    }
}
