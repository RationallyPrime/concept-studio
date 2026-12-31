import ConceptCore
import SwiftUI

enum VoiceProviderFilter: String, CaseIterable, Identifiable {
    case all = "All providers"
    case gemini = "Gemini"
    case openAI = "OpenAI"
    case local = "Local"

    var id: String {
        rawValue
    }

    func matches(_ provider: VoiceCastingProvider) -> Bool {
        switch self {
        case .all: true
        case .gemini: provider == .gemini
        case .openAI: provider == .openAI
        case .local: provider == .local
        }
    }
}

extension VoiceCastingView {
    static let deskWidth: CGFloat = 400
    static let browserWidth: CGFloat = 300
    /// The two panes, the gap between them and the page's padding.
    static let minimumWidth = deskWidth + 16 + browserWidth + 40
}

struct VoiceCastingBrowser: View {
    let roleName: String
    let casting: CharacterVoiceCasting
    let allVoices: [VoiceCatalogEntry]
    let visibleVoices: [VoiceCatalogEntry]
    let selectedVoice: VoiceCatalogEntry?
    let playingRecordingID: UUID?
    let readOnly: Bool
    @Binding var searchText: String
    @Binding var providerFilter: VoiceProviderFilter
    @Binding var shortlistedOnly: Bool
    @Binding var recordedOnly: Bool
    let onSelect: (VoiceCatalogEntry) -> Void
    let onToggleShortlist: (VoiceCatalogEntry) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                TextField("Find a voice", text: $searchText)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("Find a voice")
                Picker("Provider", selection: $providerFilter) {
                    ForEach(VoiceProviderFilter.allCases) { option in
                        Text(option.rawValue).tag(option)
                    }
                }
                .labelsHidden()
                .frame(width: 130)
                .accessibilityLabel("Filter by provider")
            }
            HStack(spacing: 8) {
                Toggle("★ Shortlisted", isOn: $shortlistedOnly)
                    .toggleStyle(.button)
                    .controlSize(.small)
                Toggle("Recorded", isOn: $recordedOnly)
                    .toggleStyle(.button)
                    .controlSize(.small)
                Spacer()
            }
            Text(countSummary)
                .font(.caption)
                .foregroundStyle(.secondary)
            Divider()
            if visibleVoices.isEmpty {
                ContentUnavailableView(
                    "No matching voices",
                    systemImage: "waveform",
                    description: Text("Clear a filter, search another voice name, or audition a reading first.")
                )
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 4) {
                            ForEach(visibleVoices) { entry in
                                voiceRow(entry).id(entry.id)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                    .onChange(of: selectedVoice?.id) { _, newID in
                        guard let newID else { return }
                        withAnimation(.easeInOut(duration: 0.15)) {
                            proxy.scrollTo(newID, anchor: .center)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var countSummary: String {
        let recordedCount = Set(casting.recordings.map(\.catalogKey)).count
        let shortlistCount = casting.shortlistedVoices.count
        return "\(visibleVoices.count) of \(allVoices.count) voices · \(recordedCount) recorded · "
            + "\(shortlistCount) shortlisted for \(roleName)"
    }

    private func voiceRow(_ entry: VoiceCatalogEntry) -> some View {
        let recordings = casting.recordings(for: entry)
        let latest = recordings.first
        let isSelected = selectedVoice == entry
        let isShortlisted = casting.isShortlisted(provider: entry.provider, voiceID: entry.voiceID)
        let isChosen = casting.isChosen(provider: entry.provider, voiceID: entry.voiceID)
        let hasApproved = recordings.contains { $0.id == casting.approvedRecordingID }
        let isPlaying = recordings.contains { $0.id == playingRecordingID }

        return HStack(spacing: 8) {
            Button { onSelect(entry) } label: {
                HStack(spacing: 8) {
                    Image(systemName: rowSymbol(isPlaying: isPlaying, hasRecording: latest != nil))
                        .font(.caption)
                        .foregroundStyle(latest != nil ? StudioStyle.accent : .secondary)
                        .frame(width: 14)
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(entry.voiceID).font(.callout.weight(isSelected ? .semibold : .regular))
                            if isChosen { badge("Voice", tint: StudioStyle.accent) }
                            if hasApproved { badge("Approved", tint: .green) }
                        }
                        HStack(spacing: 6) {
                            Text(entry.provider.displayName)
                            if let latest {
                                Text("· \(String(format: "%.1f s", latest.audioFormat.durationSeconds))")
                                if recordings.count > 1 { Text("· \(recordings.count) takes") }
                            } else {
                                Text("· Not recorded yet")
                            }
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .padding(.vertical, 6)
                .padding(.horizontal, 8)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("\(entry.voiceID), \(entry.provider.displayName)")

            Button {
                onToggleShortlist(entry)
            } label: {
                Image(systemName: isShortlisted ? "star.fill" : "star")
                    .foregroundStyle(isShortlisted ? Color.orange : Color.secondary)
            }
            .buttonStyle(.plain)
            .disabled(readOnly)
            .padding(.trailing, 8)
            .accessibilityLabel(isShortlisted ? "Remove \(entry.voiceID) from shortlist" : "Shortlist \(entry.voiceID)")
        }
        .background(
            isSelected ? StudioStyle.accent.opacity(0.14) : Color.clear,
            in: RoundedRectangle(cornerRadius: 7)
        )
    }

    private func rowSymbol(isPlaying: Bool, hasRecording: Bool) -> String {
        if isPlaying { return "speaker.wave.2.fill" }
        return hasRecording ? "play.fill" : "circle"
    }

    private func badge(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(tint.opacity(0.16), in: Capsule())
            .foregroundStyle(tint)
    }
}

/// Compact Cast & World character summary shown on CastAssetPage only when voice casting is visible.
struct CastAssetVoiceSection: View {
    let session: StudioSession
    let asset: ProductionAsset
    let project: ProductionProject
    let onOpen: (() -> Void)?
    @State private var player = VoiceCastingPlayer()

    private var casting: CharacterVoiceCasting {
        project.voiceOwner(of: asset).voiceCasting ?? CharacterVoiceCasting()
    }

    var body: some View {
        if session.showsVoiceCasting, let onOpen,
           asset.role == .character || asset.voiceCasting != nil {
            content(onOpenCasting: onOpen)
        }
    }

    private func content(onOpenCasting: @escaping () -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Voice casting").font(.headline)
                Spacer()
                CastLink("Open voice casting…") { onOpenCasting() }
            }
            Divider()
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                GridRow {
                    Text("Chosen voice").foregroundStyle(.secondary)
                    Text(casting.chosenVoice?.label ?? "None chosen yet")
                }
                GridRow {
                    Text("Approved performance").foregroundStyle(.secondary)
                    if let approved = casting.approvedRecording {
                        HStack(spacing: 8) {
                            Text(
                                "\(approved.provider.displayName) · \(approved.voiceID) · "
                                    + String(format: "%.1f s", approved.audioFormat.durationSeconds)
                            )
                            Button(
                                player.isPlaying && player.activeRecordingID == approved.id ? "Stop" : "Play",
                                systemImage: player.isPlaying && player.activeRecordingID == approved.id
                                    ? "stop.fill" : "play.fill"
                            ) {
                                toggleApprovedPlayback(approved)
                            }
                            .controlSize(.small)
                        }
                    } else {
                        Text("None approved yet").foregroundStyle(.secondary)
                    }
                }
                if !casting.recordings.isEmpty || !casting.shortlistedVoices.isEmpty {
                    GridRow {
                        Text("Auditions").foregroundStyle(.secondary)
                        Text(
                            "\(casting.recordings.count) saved · \(casting.shortlistedVoices.count) shortlisted"
                        )
                    }
                }
            }
            .font(.callout)
            if let error = player.errorMessage {
                StudioNotice(error, symbol: "exclamationmark.triangle")
            }
        }
        .onDisappear { player.stop() }
    }

    private func toggleApprovedPlayback(_ record: VoiceAuditionRecord) {
        if player.isPlaying, player.activeRecordingID == record.id {
            player.stop()
            return
        }
        do {
            let url = try record.verifiedSource(in: project.directory)
            player.play(url: url, recordingID: record.id, audioFormat: record.audioFormat)
        } catch {
            player.stop()
        }
    }
}
