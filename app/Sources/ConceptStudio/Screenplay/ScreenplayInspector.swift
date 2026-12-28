import AVKit
import PrevisCore
import ShotsMedia
import SwiftUI

/// What the film has for the selected words: their scenes and shots, the chosen takes and where the cut plays them.
struct ScreenplayInspector: View {
    let session: StudioSession
    let project: ProductionProject
    let screenplay: ProductionScreenplay
    let coverage: ScreenplayCoverage
    @State private var linking = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let selection = session.screenplay.selection { passage(selection) } else {
                    Text("Select a passage to see the shots that cover it. Shift-click selects several.")
                        .foregroundStyle(StudioStyle.supportingText)
                }
                review
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(18).frame(maxWidth: .infinity, alignment: .leading)
        }
        .sheet(isPresented: $linking) {
            if let selection = session.screenplay.selection {
                ScreenplayLinkSheet(
                    project: project, screenplay: screenplay, selection: selection
                ) { added, removed in
                    session.editScreenplay { $0.change(selection, adding: added, removing: removed) }
                }
            }
        }
    }

    @ViewBuilder private func passage(_ selection: ClosedRange<Int>) -> some View {
        let passages = selection.map { screenplay.script.passages[$0] }
        let targets = targets(in: selection)
        VStack(alignment: .leading, spacing: 4) {
            Text(caption(passages)).font(.caption).foregroundStyle(StudioStyle.supportingText)
            Text(ScreenplayText.styled(passages.filter { $0.kind != .character }.map(\.text).joined(separator: "\n")))
                .font(.system(size: 15, weight: .semibold)).lineLimit(5)
            if let heading = screenplay.script.heading(of: selection.lowerBound), heading.id != passages[0].id {
                Text(heading.text).font(.caption).foregroundStyle(StudioStyle.supportingText)
            }
        }
        let scenes = targets.map(\.sceneID).reduce(into: [SceneID]()) { if !$0.contains($1) { $0.append($1) } }
        ForEach(scenes, id: \.self) { id in
            sceneSection(id, targets: targets.filter { $0.sceneID == id }, selection: selection)
        }
        if targets.isEmpty { gap(selection) }
        Button(targets.isEmpty ? "Link to the film…" : "Change links…") { linking = true }
            .buttonStyle(PrintButtonStyle(kind: targets.isEmpty ? .primary : .secondary))
            .disabled(!project.isWritable || project.scenes.isEmpty)
    }

    private func caption(_ passages: [Screenplay.Passage]) -> String {
        if let speaker = passages[0].speaker, passages.allSatisfy({ $0.speaker == speaker }) { return speaker }
        return passages.count == 1 ? passages[0].kind.label : "\(passages.count) passages"
    }

    private func targets(in selection: ClosedRange<Int>) -> [ScreenplayLinks.Target] {
        selection.flatMap(screenplay.targets).reduce(into: []) { if !$0.contains($1) { $0.append($1) } }
    }

    // MARK: - Nothing linked

    @ViewBuilder private func gap(_ selection: ClosedRange<Int>) -> some View {
        let scenes = screenplay.scenes(at: selection.lowerBound)
        VStack(alignment: .leading, spacing: 8) {
            Label("No shot is linked to this passage", systemImage: "circle.dashed").font(.callout.weight(.semibold))
            ForEach(scenes, id: \.self) { id in
                if let index = project.scenes.firstIndex(where: { $0.id == id }) {
                    Button("Open \(index + 1). \(project.scenes[index].name)") { session.openCut(id, on: nil) }
                        .help("The scene confirmed for this heading")
                }
            }
        }
    }

    // MARK: - One scene of the film

    @ViewBuilder private func sceneSection(
        _ id: SceneID, targets: [ScreenplayLinks.Target], selection: ClosedRange<Int>
    ) -> some View {
        let shots = Set(targets.compactMap(\.shotID))
        VStack(alignment: .leading, spacing: 10) {
            Divider()
            if let scene = coverage.scenes[id] {
                HStack(alignment: .firstTextBaseline) {
                    Text("\(scene.number). \(scene.scene.name)").font(.callout.weight(.semibold))
                    Spacer(minLength: 6)
                    Button("Open") { session.openCut(id, on: nil) }.help("Open this scene in Edit")
                }
                if let section = scene.section(of: shots) {
                    ScreenplaySectionPlayer(section: section).id(scene.content(of: shots))
                }
            }
            ForEach(targets, id: \.self) { target in
                if let row = coverage.row(for: target) { shot(row) } else {
                    Text("Reading the cut…").font(.callout).foregroundStyle(StudioStyle.supportingText)
                }
            }
        }
    }

    @ViewBuilder private func shot(_ row: ScreenplayCoverage.Row) -> some View {
        if let problem = row.problem {
            Label(problem, systemImage: "exclamationmark.triangle").font(.callout)
                .foregroundStyle(InstantPrint.attentionText)
        } else if let shot = row.shot, let scene = row.scene {
            VStack(alignment: .leading, spacing: 6) {
                HStack(alignment: .firstTextBaseline) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(shot.name).font(.callout.weight(.medium))
                        Text(takeLabel(row)).font(.caption).foregroundStyle(StudioStyle.supportingText)
                    }
                    Spacer(minLength: 6)
                    Button("Open shot") {
                        session.openShotFromScript(scene.scene.id, shot.id, showingTakes: row.takeID != nil)
                    }
                }
                ForEach(scene.placements(of: [shot.id])) { placement in
                    Button { session.openCut(scene.scene.id, on: placement.id) } label: {
                        HStack(spacing: 8) {
                            Group {
                                if let url = placement.url {
                                    PhotoView(url: url, fill: true, time: placement.range.start)
                                } else {
                                    Rectangle().strokeBorder(.secondary, style: .init(lineWidth: 1, dash: [3]))
                                }
                            }.frame(width: 64, height: 36).clipped()
                            VStack(alignment: .leading, spacing: 1) {
                                Text(Self.span(placement)).font(.callout).monospacedDigit().underline()
                                if let issue = placement.issue { Text(issue).font(.caption) }
                            }
                        }.contentShape(Rectangle())
                    }.buttonStyle(.plain).help("Open Edit at this placement")
                }
            }
        } else {
            Label("The whole scene is linked. No shot is linked yet.", systemImage: "circle").font(.callout)
        }
    }

    private func takeLabel(_ row: ScreenplayCoverage.Row) -> String {
        guard let shot = row.shot, row.takeID != nil else {
            return row.state == .notInCut ? "No chosen take. Not in the cut." : "No chosen take"
        }
        let take = row.scene?.takeNumbers[shot.id].map { "Take \($0) chosen" } ?? "Take chosen"
        return row.state == .notInCut ? take + ". Not in the cut." : take
    }

    static func span(_ placement: SceneCut.Placement) -> String {
        "\(clock(placement.offset)) – \(clock(placement.offset + placement.duration)) in the cut"
    }

    /// Minutes, seconds and frames of the cut, which always runs at 24 frames a second.
    private static func clock(_ time: CMTime) -> String {
        let frames = time.convertScale(24, method: .default).value
        return String(format: "%lld:%02lld.%02lld", frames / 1440, frames / 24 % 60, frames % 24)
    }

    // MARK: - Links from an earlier script

    @ViewBuilder private var review: some View {
        let links = screenplay.needingReview
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Label(
                    links.count == 1 ? "1 link needs review" : "\(links.count) links need review",
                    systemImage: "exclamationmark.triangle"
                ).font(.callout.weight(.semibold)).foregroundStyle(InstantPrint.attentionText)
                Text("The script has changed since these were confirmed, so Studio doesn’t guess where they belong. "
                    + "Link the new passage, then remove the old link. The film itself hasn’t changed.")
                    .font(.caption).foregroundStyle(StudioStyle.supportingText)
                ForEach(links) { link in
                    HStack(alignment: .firstTextBaseline) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(link.passage.text).font(.callout).lineLimit(2)
                            Text(names(link.targets)).font(.caption).foregroundStyle(StudioStyle.supportingText)
                        }
                        Spacer(minLength: 6)
                        Button("Find") { find(link.passage.text) }.help("Look for these words in the script")
                        Button("Remove") { session.editScreenplay { $0.removeLink(link.id) } }
                            .disabled(!project.isWritable)
                    }
                }
            }
        }
    }

    private func find(_ text: String) {
        if let index = screenplay.script.search(text).first { session.screenplay.select(index ... index) } else {
            session.errorMessage = "Those words aren’t in the script anymore."
        }
    }

    private func names(_ targets: [ScreenplayLinks.Target]) -> String {
        targets.map { target in
            guard let scene = project.scenes.first(where: { $0.id == target.sceneID }) else { return "Missing scene" }
            guard let id = target.shotID else { return scene.name }
            return scene.name + " · " + (scene.shots.first { $0.id == id }?.name ?? "Missing shot")
        }.joined(separator: ", ")
    }
}

/// Plays only the linked placements, trimmed as they are in the cut. Its identity is what it plays, so a new cut
/// gets a new player and the old one stops.
private struct ScreenplaySectionPlayer: View {
    let section: SceneCut
    @State private var player = AVPlayer()
    @State private var loading: Task<Void, Never>?
    @State private var loaded = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if loaded {
                VideoPlayer(player: player).aspectRatio(section.size, contentMode: .fit).frame(maxHeight: 340)
            }
            Button(loading != nil ? "Loading…" : "Play what’s in the cut", systemImage: "play.fill") { play() }
                .disabled(loading != nil)
            if let failure { Text(failure).font(.caption).foregroundStyle(InstantPrint.attentionText) }
        }
        .onDisappear { stop() }
    }

    private func stop() {
        loading?.cancel()
        loading = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        loaded = false
    }

    private func play() {
        failure = nil
        guard !loaded else {
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
            return player.play()
        }
        loading = Task {
            do {
                let item = try await SceneMovie.playerItem(section)
                guard !Task.isCancelled else { return }
                player.replaceCurrentItem(with: item)
                loaded = true
                player.play()
            } catch {
                guard !Task.isCancelled else { return }
                failure = StudioSession.describe(error)
            }
            loading = nil
        }
    }
}
