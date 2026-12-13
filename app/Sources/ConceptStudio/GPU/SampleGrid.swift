import ConceptCore
import Foundation

/// A training run's sample pictures as the cloud GPU lists them: one row per step, one column per
/// sample prompt. A cell without a path is a picture that was never drawn or is gone; a row without
/// a checkpoint is a step whose weights the trainer has already removed.
struct SampleGrid: Decodable, Equatable, Sendable {
    struct Source: Equatable, Sendable {
        let runID: String
        let volumeID: String
        let podID: String
        let agentRevision: Int
    }

    struct Cell: Decodable, Equatable, Sendable {
        let prompt: Int
        let path: String?

        var isMovie: Bool {
            guard let path else { return false }
            return Sources.isVideo(Sources.suffix(of: path))
        }
    }

    struct Row: Decodable, Equatable, Sendable, Identifiable {
        let step: Int
        let base: Bool
        let checkpoint: String?
        let kept: Bool
        let cells: [Cell]

        var id: Int {
            step
        }

        var title: String {
            base ? "Before training" : "Step \(step)"
        }
    }

    let runID: String
    let prompts: [String]
    let seed: Int?
    let sampleEvery: Int
    let rows: [Row]

    enum CodingKeys: String, CodingKey {
        case runID = "run_id", prompts, seed, sampleEvery = "sample_every", rows
    }

    /// Pictures the run should have drawn by now and has not.
    var missingPictures: Int {
        guard sampleEvery > 0 else { return 0 }
        return rows.filter { $0.step % sampleEvery == 0 }.flatMap(\.cells).count { $0.path == nil }
    }
}

/// The four pictures every sampled checkpoint draws, so a column shows one prompt and one seed at
/// every step and the only thing that changes down it is the training.
enum SampleGridPlan {
    static let columns = ["Neutral portrait", "Profile", "Unfamiliar setting", "Difficult expression"]

    static func prompts(triggers: [String]) -> [String] {
        let subject = triggers.joined(separator: " ")
        return [
            "\(subject), head and shoulders portrait facing the camera, neutral expression, plain background, "
                + "soft even light",
            "\(subject), side profile of the head and shoulders, plain background, soft even light",
            "\(subject) standing in a crowded outdoor market at dusk, seen from the waist up",
            "\(subject) laughing hard with eyes squeezed shut, close up",
        ]
    }

    /// AI Toolkit samples the final weights even when training ends between checkpoints.
    static func pictures(steps: Int, every: Int, trainer: String) -> Int {
        guard steps > 0, every > 0 else { return 0 }
        let extra = trainer == "aitoolkit" && !steps.isMultiple(of: every) ? 1 : 0
        let checkpoints = steps / every + extra
        guard checkpoints < Int.max / columns.count else { return Int.max }
        return (checkpoints + 1) * columns.count
    }

    static func column(_ index: Int) -> String {
        columns.indices.contains(index) ? columns[index] : "Prompt \(index + 1)"
    }
}
