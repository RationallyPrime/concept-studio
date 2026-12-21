import CryptoKit
import Foundation
import PrevisCore
import ShotsMedia
import SwiftUI

/// What each window of a long take will see, before anything is paid for. The frames, guides and largest token
/// count are known from the plan. The labels come from the beat prompts, which are written when a take is made, so they
/// are shown
/// only from a take that was made from this same plan.
struct LongTakeCoverage: Equatable {
    struct Window: Equatable, Identifiable {
        let id: Int
        /// The frames whose action this window's prompt describes.
        let beat: ClosedRange<Int>
        /// Every frame the window can reach. Windows move a little between steps, so this is the widest span.
        let reach: ClosedRange<Int>
        let overlaps: [Int]
        let keys: [ShotFrameEndpoint]
        let targetTokens: Int
        let written: TakeRefPackWindow?
    }

    let windows: [Window]
    /// Reference tokens when a window carries the whole cast, which is also the most it can carry.
    let referenceLimit: Int
    let hasReferences: Bool
    /// Who or what each reference tag stands for.
    let names: [String: String]
    /// A group whose size the pack does not give.
    let unmeasured: [String]
    let follow: Follow
    let writtenBy: UUID?

    enum Follow: Equatable {
        case off, everyFrame, edges
        /// Follow the blocking is on, but there is no blocking to send.
        case nothingToFollow
    }

    /// Nil for anything that is not an H3 long take.
    static func of(
        _ shot: Shot, in scene: PrevisScene, plan: ShotPlan, takes: [TakeRecord], project: ProductionProject
    ) throws -> Self? {
        guard shot.model == .h3, plan.hasValidDuration(for: shot), plan.recipe(for: shot) == .longTake
        else { return nil }
        let timing = try plan.promptTiming(for: shot)
        let references = try project.renderContext(
            scene: scene, shot: shot, plan: plan, videoLatentLimit: FrameGrid.videoLatents(for: shot.frameCount)
        ).references
        let stagger = try ShotPlan.graph().value(
            at: .init(node: "27", input: "continuity.stagger"), overrides: plan.overrides
        )?.boolValue ?? true
        // The same calculation as the frozen take. With no beat text it gives every window the whole cast.
        let limits = try ShotPlan.refPackWindows(
            references ?? ShotReferenceMap(groups: [], pictureCount: 0, videoCount: 0, audioCount: 0),
            prompts: Array(repeating: "", count: timing.beatFrames.count), timing: timing,
            canvas: ShotFrame(shot: shot, plan: plan).resolution(), stagger: stagger
        )
        let cast = try project.castDigest(scene: scene, plan: plan, references: references)
        let source = takes.last { $0.wasMade(from: plan, shot: shot, scene: scene, cast: cast) }
        let written = source?.request.refPackWindows
        let layouts = ShotPlan.windowStarts(timing, stagger: stagger)
        let neighbors = ShotPlan.overlappingWindows(timing, stagger: stagger)
        var first = 0
        let windows = timing.beatFrames.indices.map { index in
            let beat = first ... (first + timing.beatFrames[index] - 1)
            first = beat.upperBound + 1
            let starts = layouts.map { $0[index] }
            let reach = FrameGrid.decodedFrame(starts.min() ?? 0)
                ... (min(shot.frameCount, FrameGrid.decodedFrame((starts.max() ?? 0) + timing.windowLatents)) - 1)
            return Window(
                id: index, beat: beat, reach: reach, overlaps: neighbors[index].sorted(),
                keys: ShotFrameEndpoint.allCases.filter {
                    plan.source(for: $0) != .none && reach.contains($0 == .first ? 0 : shot.frameCount - 1)
                },
                targetTokens: limits[index].targetTokens,
                written: written.flatMap { $0.indices.contains(index) ? $0[index] : nil }
            )
        }
        let follow: Follow = plan.restyle != nil ? .edges : !plan.branches.contains(.controlVideo) ? .off
            : shot.hasBlocking(in: scene) ? .everyFrame : .nothingToFollow
        return Self(
            windows: windows, referenceLimit: limits.map(\.referenceTokens).max() ?? 0,
            hasReferences: references?.groups.isEmpty == false,
            names: (references?.groups ?? []).reduce(into: [:]) { names, group in
                for tag in group.tags {
                    names[tag] = group.name
                }
            },
            unmeasured: references?.groups.filter { $0.windowTokens == nil }.map(\.name) ?? [],
            follow: follow, writtenBy: written == nil ? nil : source?.id
        )
    }
}

extension TakeRecord {
    /// Whether the take came from this very shot, staging, plan and cast. Its name, number and seed do not change a
    /// window.
    func wasMade(from plan: ShotPlan, shot: Shot, scene: PrevisScene, cast: String) -> Bool {
        func comparable(_ plan: ShotPlan) -> ShotPlan {
            var plan = plan
            plan.runName = nil
            plan.runNumberOffset = nil
            plan.frameHistory = nil
            plan.fixedSeed = nil
            return plan
        }
        func comparable(_ shot: Shot) -> Shot {
            var shot = shot
            shot.name = ""
            shot.results = []
            return shot
        }
        guard canReuseSettings, let setup, setup.cast == cast else { return false }
        return comparable(setup.shot) == comparable(shot) && setup.blocking == scene.pinnedBlocking(for: shot.id)
            && comparable(setup.plan) == comparable(plan.resolvingBlocking(for: shot, in: scene))
    }
}

extension ProductionProject {
    /// What the written beats depend on outside the plan: who each scene actor is bound to, the labels and
    /// descriptions, and the exact RefPack files. A route that uses the latest build changes when a newer one lands.
    func castDigest(scene: PrevisScene, plan: ShotPlan, references: ShotReferenceMap?) throws -> String {
        struct Cast: Encodable {
            let entities: [PrevisEntity]
            let references: ShotReferenceMap?
            let files: [String]
        }
        let files = try resolvedRefPackSelection(for: plan.routes).records.flatMap { record in
            [.refpackVisual, .refpackAudio].compactMap { record.artifact(for: $0)?.sha256.lowercased() }
        }
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let data = try encoder.encode(Cast(entities: scene.entities, references: references, files: files))
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

struct LongTakeCoverageView: View {
    let project: ProductionProject
    let scene: PrevisScene
    let shot: Shot
    let plan: ShotPlan
    let takes: [TakeRecord]
    /// Finished RefPack builds. A new one can replace the latest pack while this is open.
    var builds: [UUID] = []
    @State var expanded = false
    @State private var result: Result<LongTakeCoverage?, any Error>?

    private struct Key: Equatable {
        let scene: PrevisScene
        let shot: Shot
        let plan: ShotPlan
        let takes: [UUID]
        let assets: [ProductionAsset]
        let builds: [UUID]
    }

    var body: some View {
        if shot.model == .h3, plan.recipe(for: shot) == .longTake {
            DisclosureGroup("What each window sees", isExpanded: $expanded) {
                content.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 6)
                    .task(id: Key(
                        scene: scene, shot: shot, plan: plan, takes: takes.map(\.id),
                        assets: project.assets, builds: builds
                    )) {
                        result = Result {
                            try LongTakeCoverage.of(shot, in: scene, plan: plan, takes: takes, project: project)
                        }
                    }
            }
            .font(.callout)
        }
    }

    @ViewBuilder private var content: some View {
        switch result {
        case let .success(coverage?):
            VStack(alignment: .leading, spacing: 10) {
                ForEach(coverage.windows) { window in
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Window \(window.id + 1)").fontWeight(.semibold)
                        ForEach(coverage.lines(for: window), id: \.self) { Text($0).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .combine)
                }
                ForEach(coverage.notes(takeName: { id in takes.first { $0.id == id }.map(takeName) }), id: \.self) {
                    Text($0).foregroundStyle(.secondary)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
        case let .failure(error):
            Label(StudioSession.describe(error), systemImage: "exclamationmark.triangle")
                .foregroundStyle(InstantPrint.attentionText).fixedSize(horizontal: false, vertical: true)
        default: ProgressView().controlSize(.small)
        }
    }

    private func takeName(_ take: TakeRecord) -> String {
        take.runName.flatMap { $0.isEmpty ? nil : "“\($0)”" } ?? "an earlier take"
    }
}

extension LongTakeCoverage {
    func lines(for window: Window) -> [String] {
        func numbers(_ windows: [Int]) -> String {
            windows.map { String($0 + 1) }.formatted(.list(type: .and))
        }
        func frames(_ range: ClosedRange<Int>) -> String {
            "\(range.lowerBound)–\(range.upperBound)"
        }
        var lines = [
            "Writer’s beat covers frames \(frames(window.beat)), reaches \(frames(window.reach))",
            "Overlaps window\(window.overlaps.count == 1 ? "" : "s") \(numbers(window.overlaps))",
        ]
        if !window.keys.isEmpty {
            lines.append("Holds the " + window.keys.map { $0.rawValue.lowercased() }.formatted(.list(type: .and)))
        }
        if let written = window.written {
            let shared = written.labels.filter { !written.beatLabels.contains($0) }
            lines.append("References: " + (written.beatLabels.isEmpty ? "none of its own"
                    : named(written.beatLabels)))
            if !shared.isEmpty { lines.append("From overlapping windows: " + named(shared)) }
            lines.append("\(window.targetTokens) output tokens, \(written.referenceTokens) reference tokens")
        } else if hasReferences {
            lines.append("\(window.targetTokens) output tokens, up to \(referenceLimit) reference tokens")
        } else {
            lines.append("\(window.targetTokens) output tokens, no references")
        }
        return lines
    }

    /// "Ava <Picture 1>, Bea <Picture 2> <Audio 1>", with each person's tags together.
    private func named(_ tags: [String]) -> String {
        var order: [String] = []
        for name in tags.map({ names[$0] ?? "" }) where !order.contains(name) {
            order.append(name)
        }
        return order.map { name in
            ([name] + tags.filter { (names[$0] ?? "") == name }).filter { !$0.isEmpty }.joined(separator: " ")
        }.joined(separator: ", ")
    }

    func notes(takeName: (UUID) -> String?) -> [String] {
        var notes: [String] = []
        if let name = writtenBy.flatMap(takeName) {
            notes.append("References are from \(name), made with these settings. A new take writes its beats again, "
                + "so its references can differ.")
        } else if hasReferences {
            notes.append("Which references each window uses is decided when the beats are written for a take.")
        }
        if !unmeasured.isEmpty {
            notes.append("Not counted: \(unmeasured.formatted(.list(type: .and))). The pack does not give its size.")
        }
        switch follow {
        case .edges: notes.append("The edge guide follows the chosen take.")
        case .everyFrame: notes.append("The blocking guide covers every frame.")
        case .off: notes.append("No blocking guide is sent.")
        case .nothingToFollow:
            notes.append("Follow the blocking is on, but this shot has no blocking. No guide will be sent.")
        }
        return notes
    }
}
