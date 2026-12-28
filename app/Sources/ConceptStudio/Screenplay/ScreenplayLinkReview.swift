import SwiftUI

/// The links a rewrite left in doubt. The ones that still fit their words aren't listed.
struct ScreenplayLinkReview: View {
    let session: StudioSession
    let project: ProductionProject
    let screenplay: ProductionScreenplay

    var body: some View {
        let links = screenplay.needingReview
        if !links.isEmpty {
            VStack(alignment: .leading, spacing: 12) {
                Divider()
                Label(
                    links.count == 1 ? "1 link needs review" : "\(links.count) links need review",
                    systemImage: "exclamationmark.triangle"
                ).font(.callout.weight(.semibold)).foregroundStyle(InstantPrint.attentionText)
                Text(explanation).font(.caption).foregroundStyle(StudioStyle.supportingText)
                ForEach(links, content: row)
            }
        }
    }

    private var explanation: String {
        let kept = screenplay.keptThroughRewrite
        let others = switch kept {
        case 0: ""
        case 1: "1 other link still fits. "
        default: "\(kept) other links still fit. "
        }
        return "The script was rewritten. " + others + "The film itself hasn’t changed."
    }

    private func row(_ link: ScreenplayLinks.Link) -> some View {
        let doubt = screenplay.doubt(about: link)
        return VStack(alignment: .leading, spacing: 5) {
            Text(link.passage.text).font(.callout).lineLimit(2)
            Text([link.passage.heading, names(link.targets)].compactMap(\.self).joined(separator: " → "))
                .font(.caption).foregroundStyle(StudioStyle.supportingText)
            Text(reason(doubt)).font(.caption)
            HStack {
                if !doubt.candidates.isEmpty {
                    Button(doubt.candidates.count == 1 ? "Show" : "Show next") { show(doubt.candidates) }
                        .help("Select the passage these words may have become")
                }
                Button("Link to selected") { confirm(link) }
                    .disabled(!project.isWritable || session.screenplay.selection == nil)
                    .help("Move this link to the passage selected in the script")
                Button("Remove") { session.editScreenplay { $0.removeLink(link.id) } }.disabled(!project.isWritable)
            }
        }
    }

    private func reason(_ doubt: ScreenplayRewrite.Doubt) -> String {
        switch doubt {
        case .changed: "These words were changed."
        case let .unclear(places) where places.count == 1:
            "The same words are in the script, but too much around them has changed to be sure."
        case let .unclear(places): "The same words are in \(places.count) places, and it isn’t clear which."
        case .gone: "These words are no longer in the script."
        }
    }

    /// Goes to the first place after the one already selected, and round again.
    private func show(_ places: [Int]) {
        let here = session.screenplay.selection?.lowerBound ?? -1
        if let next = places.first(where: { $0 > here }) ?? places.first { session.screenplay.select(next ... next) }
    }

    /// A click on a name selects everything said, so the link goes to the passage of its own kind.
    private func confirm(_ link: ScreenplayLinks.Link) {
        guard let selection = session.screenplay.selection else { return }
        let same = selection.first { screenplay.script.passages[$0].kind == link.passage.kind }
        session.editScreenplay { $0.confirm(link.id, at: same ?? selection.lowerBound) }
    }

    private func names(_ targets: [ScreenplayLinks.Target]) -> String {
        targets.map { target in
            guard let scene = project.scenes.first(where: { $0.id == target.sceneID }) else { return "Missing scene" }
            guard let id = target.shotID else { return scene.name }
            return scene.name + " · " + (scene.shots.first { $0.id == id }?.name ?? "Missing shot")
        }.joined(separator: ", ")
    }
}
