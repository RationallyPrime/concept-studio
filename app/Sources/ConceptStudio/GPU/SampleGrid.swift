import ConceptCore
import Foundation

/// A training run's sample pictures as the cloud GPU lists them: one row per step, one column per
/// sample prompt. A cell without a path is a picture that was never drawn or is gone; a row without
/// a checkpoint is a step whose weights the trainer has already removed.
struct SampleGrid: Decodable, Equatable, Sendable {
    struct Cell: Decodable, Equatable, Sendable {
        let prompt: Int
        let path: String?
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

    /// How many extra pictures sampling adds to a run: one row before training and one per checkpoint.
    static func pictures(steps: Int, every: Int) -> Int {
        every > 0 ? (steps / every + 1) * columns.count : 0
    }

    static func column(_ index: Int) -> String {
        columns.indices.contains(index) ? columns[index] : "Prompt \(index + 1)"
    }
}
