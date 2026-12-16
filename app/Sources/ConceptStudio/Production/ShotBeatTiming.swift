import ConceptCore
import PrevisCore
import SwiftUI

struct ShotBeatTiming: View {
    let shot: Shot
    @Binding var plan: ShotPlan
    let advanced: Bool
    @State private var problem: String?

    var body: some View {
        if advanced, let timing = try? plan.promptTiming(for: shot) {
            DisclosureGroup("Beat timing") {
                VStack(alignment: .leading, spacing: 6) {
                    Text(
                        "Set the first frame of each later beat. Frame zero starts the take. The camera keeps rolling."
                    )
                    let starts = timing.beatFrames.dropLast().reduce(into: [Int]()) { result, count in
                        result.append((result.last ?? 0) + count)
                    }
                    let grid = ShotPlan.latentCuts(
                        for: timing.beatFrames, latents: FrameGrid.videoLatents(for: shot.frameCount)
                    ).map(FrameGrid.decodedFrame)
                    ForEach(starts.indices, id: \.self) { index in
                        Stepper("Beat \(index + 2) · frame \(starts[index])") {
                            shift(starts, index, by: 1)
                        } onDecrement: {
                            shift(starts, index, by: -1)
                        }
                        if starts[index] != grid[index + 1] {
                            Text("H3 switches prompts at frame \(grid[index + 1]).").foregroundStyle(.secondary)
                        }
                    }
                    Text(
                        "Sound can carry over by up to \(timing.handOverSeconds.formatted()) seconds."
                    )
                    Toggle("Rework abrupt hand-overs", isOn: Binding(
                        get: { (plan.controls["27.frozen_steps"]?.intValue ?? 0) != 0 },
                        set: { plan.controls["27.frozen_steps"] = $0 ? .int(-1) : nil }
                    ))
                    Text("A rough join can add about half a sampling pass. Smooth joins cost no extra steps.")
                    if let problem { Text(problem).foregroundStyle(InstantPrint.attentionText) }
                    if plan.h3BeatStarts != nil { reset }
                }
                .font(.caption).fixedSize(horizontal: false, vertical: true)
            }
        } else if plan.h3BeatStarts != nil, (try? plan.promptTiming(for: shot)) == nil {
            reset
        }
    }

    private var reset: some View {
        Button("Restore even spacing") {
            plan.h3BeatStarts = nil
            problem = nil
        }
    }

    private func shift(_ starts: [Int], _ index: Int, by frames: Int) {
        var candidate = plan
        var changed = starts
        changed[index] += frames
        candidate.h3BeatStarts = changed
        do {
            _ = try candidate.promptTiming(for: shot)
            plan = candidate
            problem = nil
        } catch {
            problem = error.localizedDescription
        }
    }
}
