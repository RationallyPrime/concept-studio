import ShotsMedia
import SwiftUI

struct ShotTakesStep: View {
    @Environment(\.isEnabled) private var isEnabled
    let project: ProductionProject
    let takes: [TakeRecord]
    @Binding var selected: UUID?
    let chosen: String?
    let placed: Bool
    let newIDs: Set<UUID>
    let live: H3CockpitLiveFeed
    let liveTakeID: UUID?
    let choosing: Bool
    let advanced: Bool
    let readOnly: Bool
    let nextShot: () -> Void
    let choose: (TakeRecord) -> Void
    let review: (UUID) -> Void
    let repair: (UUID) -> Void

    private var index: Int? {
        takes.firstIndex { $0.id == selected } ?? takes.firstIndex { $0.id == liveTakeID } ?? takes.indices.last
    }

    var body: some View {
        ShotStepColumns {
            ShotColumnHeading("Takes", help: ShotStepHelp.takes)
            if !newIDs.isEmpty {
                Text("\(newIDs.count) new since you last looked").font(.subheadline).foregroundStyle(.secondary)
            }
            if takes.isEmpty { Text("No takes").foregroundStyle(.secondary) }
            ForEach(takes.indices.reversed(), id: \.self) { row in
                takeRow(takes[row], number: row + 1)
            }
            if placed { Button("Next shot", action: nextShot) }
        } center: {
            ShotColumnHeading(index.map { "Take \($0 + 1)" } ?? "Take", help: ShotStepHelp.takePreview)
            if let index {
                let take = takes[index]
                Text(take.execution.state.label).font(.subheadline).foregroundStyle(.secondary)
                if isEnabled { preview(take) }
                if let failure = take.execution.failure { Text(failure).foregroundStyle(InstantPrint.attentionText) }
                Text(metadata(take)).font(.caption).foregroundStyle(.secondary)
                actions(take)
            }
        } right: {
            ShotColumnHeading("This take", help: ShotStepHelp.takeDetails)
            if let index {
                let take = takes[index]
                if take.runName == "" {
                    Text("A run name could not be generated for this take.").foregroundStyle(.secondary)
                }
                if !take.outputs.isEmpty {
                    Text("Delivered files").font(.headline)
                    ForEach(take.outputs, id: \.relativePath) { output in
                        if let url = ReferenceAssetCatalog.safeRelativeURL(
                            output.relativePath,
                            base: project.directory
                        ) {
                            Button(url.lastPathComponent) { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                                .help(output.role.rawValue + " · SHA-256 " + output.digest)
                        }
                    }
                    Divider()
                }
                if let prompt = take.execution.submittedPrompt {
                    DisclosureGroup("Submitted prompts") {
                        Text(prompt).textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .id(take.id)
                }
                TakeSettingsDetails(take: take, projectDirectory: project.directory, advanced: advanced)
            }
        }
        .onChange(of: liveTakeID) { old, _ in
            // Keep the same attempt on screen when its live feed closes and its movie arrives.
            if selected == nil, let old { selected = old }
        }
    }

    private func movieURL(_ take: TakeRecord) -> URL? {
        take.completedMovie.flatMap { ReferenceAssetCatalog.safeRelativeURL($0.relativePath, base: project.directory) }
    }

    private func takeRow(_ take: TakeRecord, number: Int) -> some View {
        let current = index.map { takes[$0].id == take.id } == true
        let isChosen = take.id.uuidString == chosen
        return Button { selected = take.id } label: {
            HStack(spacing: 8) {
                Group {
                    if let movie = movieURL(take) {
                        PhotoView(url: movie, fill: true)
                    } else { Image(systemName: "film") }
                }
                .frame(width: 54, height: 44).background(.quaternary).clipped()
                VStack(alignment: .leading, spacing: 4) {
                    Text("Take \(number)").font(.subheadline.bold())
                    if isChosen {
                        Label(placed ? "In the scene" : "Chosen", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(InstantPrint.developerButton)
                    } else { Text(newIDs.contains(take.id) ? "New" : take.execution.state.label) }
                }
                .font(.caption)
            }
            .padding(5)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(current ? StudioStyle.accent.opacity(0.14) : .clear, in: RoundedRectangle(cornerRadius: 4))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(current ? .isSelected : [])
    }

    @ViewBuilder private func preview(_ take: TakeRecord) -> some View {
        if let url = movieURL(take), let media = take.completedMovie?.media {
            screen { GeneratedVideo(url: url).id(url) }
            Text(Duration.seconds(media.durationSeconds).formatted(.time(pattern: .minuteSecond)))
                .font(.caption.monospacedDigit())
        } else if take.id == liveTakeID {
            if live.hasPreview { screen { H3CockpitLivePreview(feed: live) } }
            if let progress = live.progress { Text(progress).font(.callout.bold()).monospacedDigit() }
        }
    }

    /// One box for the live preview and the clip that replaces it. Its height comes from the column, never from
    /// its own width: a player whose height follows its width inside a scroll view makes the scroll bar come and
    /// go, and AppKit ends that loop by raising an exception.
    private func screen(@ViewBuilder _ content: () -> some View) -> some View {
        Color.black.containerRelativeFrame(.vertical) { height, _ in height * 0.6 }.overlay(content: content)
    }

    @ViewBuilder private func actions(_ take: TakeRecord) -> some View {
        if movieURL(take) != nil {
            Button(chosen == take.id.uuidString ? (placed ? "Open in scene" : "Add to scene") : "Choose") {
                choose(take)
            }.disabled(choosing || readOnly)
            Button("Repair") { repair(take.id) }.disabled(readOnly)
        } else if take.repair != nil, take.execution.state == .failed {
            Button("Retry repair…") { review(take.id) }.disabled(readOnly)
        }
        if let playable = take.completedMovie == nil ? takes.last(where: { $0.completedMovie != nil }) : take {
            Button("Compare in Take review") { review(playable.id) }
        }
    }

    private func metadata(_ take: TakeRecord) -> String {
        let receipt = take.request.recipeID.title + (advanced ? " · seed \(take.request.seed)" : "")
        let time = take.execution.deliveredAt ?? take.playableOutput?.downloadedAt ?? take.execution.queuedAt
        return receipt + " · " + time.formatted(.relative(presentation: .named, unitsStyle: .abbreviated))
    }
}
