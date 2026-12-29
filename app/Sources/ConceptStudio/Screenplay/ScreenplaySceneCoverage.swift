import PrevisCore
import SwiftUI

/// How much of the script the film has: what plays in the cut, what is only planned and what has no shot.
struct ScreenplayTally: Equatable {
    /// Passages, by their place in the script.
    private(set) var inCut: [Int] = []
    /// A shot is linked, and it has no place in the cut or no take to play there.
    private(set) var planned: [Int] = []
    private(set) var withoutShot: [Int] = []

    /// Names, how a line is said, notes and transitions aren't filmed on their own, so they aren't counted.
    /// With a scene, only that scene's shots count.
    init(
        _ passages: some Sequence<Int>,
        in screenplay: ProductionScreenplay,
        coverage: ScreenplayCoverage,
        scene: SceneID? = nil
    ) {
        for index in passages where screenplay.script.passages[index].kind.isFilmed {
            let targets = screenplay.targets(at: index).filter {
                $0.shotID != nil && (scene == nil || $0.sceneID == scene)
            }
            switch coverage.state(for: targets) {
            case .inCut: inCut.append(index)
            case .noMovie, .notInCut: planned.append(index)
            case .sceneOnly, .missing, nil: withoutShot.append(index)
            }
        }
    }
}

extension Screenplay.Kind {
    var isFilmed: Bool {
        [.action, .sound, .dialogue, .lyric, .centered].contains(self)
    }
}

/// A scene's part of the script beside its cut in Review.
struct ScreenplaySceneCoverage: View {
    let session: StudioSession
    let project: ProductionProject
    let scene: PrevisScene
    let engine: EditorialReviewEngine
    /// Closes Review, for a passage that is looked at in the script instead.
    let leave: () -> Void
    @State private var coverage: ScreenplayCoverage?
    /// Nil until the director folds it or opens it. A long list would push the notes out of view.
    @State private var expanded: Bool?

    var body: some View {
        if let screenplay = session.screenplay.screenplay {
            let passages = screenplay.script.passages.indices.filter { screenplay.scenes(at: $0).contains(scene.id) }
            if !passages.isEmpty {
                // Never empty: a task on a view with nothing in it doesn't run.
                PrintPanel {
                    if let coverage {
                        panel(
                            ScreenplayTally(passages, in: screenplay, coverage: coverage, scene: scene.id),
                            screenplay, coverage
                        )
                    } else {
                        Text("Reading the script’s coverage…").font(.callout)
                            .foregroundStyle(InstantPrint.inkSecondary)
                    }
                }
                // A take’s file can come back without any edit, so what plays counts as well as the revision.
                .task(id: [engine.revision] + engine.cut.placements.map { $0.url?.path ?? "" }) {
                    guard let read = try? await ScreenplayCoverage(project, scenes: [scene.id]) else { return }
                    coverage = read
                }
            }
        }
    }

    private func panel(
        _ tally: ScreenplayTally, _ screenplay: ProductionScreenplay, _ coverage: ScreenplayCoverage
    ) -> some View {
        let count = tally.inCut.count + tally.planned.count + tally.withoutShot.count
        return DisclosureGroup(isExpanded: Binding(get: { expanded ?? (count <= 12) }, set: { expanded = $0 })) {
            VStack(alignment: .leading, spacing: 14) {
                group("In the cut", .inCut, tally.inCut, screenplay, coverage)
                group("Planned, not in the cut", .notInCut, tally.planned, screenplay, coverage)
                group("No shot yet", .sceneOnly, tally.withoutShot, screenplay, coverage)
                let extra = unscripted(screenplay)
                if !extra.isEmpty {
                    Text("In the cut without a passage: " + extra.joined(separator: ", "))
                        .font(.callout).foregroundStyle(InstantPrint.inkSecondary)
                }
            }.padding(.top, 10)
        } label: {
            HStack(alignment: .firstTextBaseline) {
                Text("Script coverage").font(.headline)
                Spacer()
                Text("\(tally.inCut.count) in the cut · \(tally.planned.count) planned · "
                    + "\(tally.withoutShot.count) without a shot")
                    .font(.caption).monospacedDigit().foregroundStyle(InstantPrint.inkSecondary)
            }
        }
    }

    @ViewBuilder private func group(
        _ title: String, _ state: ScreenplayCoverage.State, _ passages: [Int],
        _ screenplay: ProductionScreenplay, _ coverage: ScreenplayCoverage
    ) -> some View {
        if !passages.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                Label("\(title) · \(passages.count)", systemImage: state.symbol).font(.callout.weight(.semibold))
                ForEach(passages, id: \.self) { index in
                    row(index, state, screenplay, coverage)
                }
            }
        }
    }

    private func row(
        _ index: Int, _ state: ScreenplayCoverage.State, _ screenplay: ProductionScreenplay,
        _ coverage: ScreenplayCoverage
    ) -> some View {
        let passage = screenplay.script.passages[index]
        let rows = screenplay.targets(at: index).filter { $0.sceneID == scene.id }.compactMap(coverage.row)
        let start = rows.compactMap(\.firstPlayingFrame).min()
        return Button {
            if state == .inCut, let start { play(from: start) } else { show(index) }
        } label: {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text(ScreenplayText.styled([passage.speaker, passage.text].compactMap(\.self).joined(separator: ": ")))
                    .lineLimit(2).multilineTextAlignment(.leading)
                Spacer(minLength: 8)
                if state == .inCut, let start {
                    Text(EditorialReviewRevision.timecode(frame: start)).monospacedDigit().underline()
                } else {
                    Text(rows.compactMap(\.shot?.name).joined(separator: ", ")).lineLimit(1)
                        .foregroundStyle(InstantPrint.inkSecondary)
                }
            }.font(.callout).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(state == .inCut ? "Play the cut from the shot linked to this passage" :
            "Go to this passage in the script")
    }

    /// Shots the cut plays that no passage is linked to, once each.
    private func unscripted(_ screenplay: ProductionScreenplay) -> [String] {
        engine.cutRows.filter { screenplay.passages(for: scene.id, shot: $0.shotID).isEmpty }
            .map(\.shotName).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    private func play(from frame: Int) {
        Task {
            await engine.playFullCut()
            engine.scrub(to: frame)
            engine.play()
        }
    }

    private func show(_ index: Int) {
        session.screenplay.select(index ... index)
        leave()
        session.selectScreenplay()
    }
}
