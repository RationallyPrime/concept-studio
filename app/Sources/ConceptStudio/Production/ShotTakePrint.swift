import SwiftUI

struct ShotTakePrint: View {
    let take: TakeRecord
    let number: Int
    let movie: URL?
    let chosen: Bool
    let placed: Bool
    let selected: Bool
    let isNew: Bool
    let inspect: () -> Void
    let choose: () -> Void
    let repair: () -> Void
    let choosing: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Button(action: inspect) {
                VStack(alignment: .leading, spacing: 6) {
                    ZStack(alignment: .bottomLeading) {
                        if let movie {
                            PhotoView(url: movie, fill: true)
                        } else {
                            Image(systemName: "film").frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                        if let media = take.playableOutput?.media {
                            Text(Duration.seconds(media.durationSeconds).formatted(.time(pattern: .minuteSecond)))
                                .font(.caption).monospacedDigit().foregroundStyle(.white)
                                .padding(.horizontal, 6).padding(.vertical, 2)
                                .background(InstantPrint.ink.opacity(0.85), in: RoundedRectangle(cornerRadius: 3))
                                .padding(5)
                        }
                    }.frame(height: 178).background(InstantPrint.chip).clipped()
                    HStack {
                        Text("Take \(number)").bold()
                        Spacer(minLength: 2)
                        Text(stateLabel)
                            .font(.system(size: 11.5)).foregroundStyle(InstantPrint.chipText)
                            .padding(.vertical, 2).padding(.horizontal, 6).background(InstantPrint.chip, in: Capsule())
                    }
                    Text(metadata).font(.system(size: 11.5)).foregroundStyle(InstantPrint.inkSecondary)
                        .lineLimit(1).help(metadata)
                    if let failure = take.execution
                        .failure { Text(failure).font(.caption).foregroundStyle(InstantPrint.attentionText) }
                }.contentShape(Rectangle())
            }.buttonStyle(.plain).help("Inspect the settings and files for take \(number)")
            if movie != nil {
                HStack(spacing: 5) {
                    Button(chosen ? (placed ? "Open in scene" : "Add to scene") : "Choose", action: choose)
                        .disabled(choosing)
                    Button("Repair", action: repair)
                }.controlSize(.small)
            } else if take.repair != nil, take.execution.state == .failed {
                Button("Retry repair…", action: repair).controlSize(.small)
            }
        }
        .font(.system(size: 13)).foregroundStyle(InstantPrint.ink).padding(6)
        .background(InstantPrint.paper).environment(\.colorScheme, .light)
        .overlay { Rectangle().strokeBorder(
            selected ? InstantPrint.developer : InstantPrint.rule,
            lineWidth: selected ? 2 : 0.6
        ) }
        .overlay { if chosen { TakeChosenMark(labelAtTop: true).padding(-3) } }
    }

    private var stateLabel: String {
        if chosen { return placed ? "In the scene" : "Chosen" }
        return isNew ? "New" : take.execution.state.label
    }

    private var metadata: String {
        let receipt = "\(take.request.recipeID.title) v\(take.request.recipeVersion) · seed \(take.request.seed)"
        let time = take.execution.deliveredAt ?? take.playableOutput?.downloadedAt ?? take.execution.queuedAt
        return receipt + " · " + time.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}
