import ConceptCore
import SwiftUI

struct VoiceCastingAuditionDesk: View {
    let session: StudioSession
    let role: ProductionAsset
    let casting: CharacterVoiceCasting
    let selectedVoice: VoiceCatalogEntry
    /// The most one audition can cost.
    let mostUSD: Double?
    let recordingsForVoice: [VoiceAuditionRecord]
    let activeRecording: VoiceAuditionRecord?
    let canStep: Bool
    let readOnly: Bool
    let auditioning: Bool
    let hasProviderKey: Bool
    @Bindable var player: VoiceCastingPlayer
    @Binding var selectedRecordingID: UUID?
    @Binding var autoplay: Bool
    @Binding var linesText: String
    @Binding var directionText: String
    @Binding var languageText: String
    let onPlayToggle: (VoiceAuditionRecord) -> Void
    let onStep: (Int) -> Void
    let onToggleShortlist: () -> Void
    let onToggleChosenVoice: () -> Void
    let onToggleApprovedPerformance: (VoiceAuditionRecord) -> Void
    let onSaveScript: () -> Void
    let onAudition: () -> Void
    let onCancelAudition: () -> Void
    let onExportRecording: (VoiceAuditionRecord) -> Void
    let onDeleteRecording: (VoiceAuditionRecord) -> Void
    let onRefreshKeys: () -> Void

    private var isShortlisted: Bool {
        casting.isShortlisted(provider: selectedVoice.provider, voiceID: selectedVoice.voiceID)
    }

    private var isChosenVoice: Bool {
        casting.isChosen(provider: selectedVoice.provider, voiceID: selectedVoice.voiceID)
    }

    private var isApprovedRecording: Bool {
        guard let activeRecording else { return false }
        return casting.approvedRecordingID == activeRecording.id
    }

    private var parsedLines: [String] {
        linesText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                voiceHeader
                playbackCard
                decisionControls
                Divider()
                scriptAndAuditionSection
                if let activeRecording {
                    metadataDisclosure(activeRecording)
                }
            }
            .padding(16)
        }
        .background(.background.secondary, in: RoundedRectangle(cornerRadius: 10))
    }

    private var voiceHeader: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text(role.name.uppercased())
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.secondary)
                Text("/")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(selectedVoice.provider.displayName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(StudioStyle.accent)
                Spacer()
                if isChosenVoice {
                    Label("Chosen voice", systemImage: "checkmark.seal.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(StudioStyle.accent)
                }
                if isApprovedRecording {
                    Label("Approved performance", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)
                }
            }
            Text(selectedVoice.voiceID)
                .font(.system(size: 28, weight: .bold))
                .accessibilityAddTraits(.isHeader)
            if let activeRecording {
                Text(recordingSummaryLine(activeRecording))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
            } else {
                let modelText = selectedVoice.provider.requestedModel ?? "Local import"
                Text("\(selectedVoice.provider.displayName) · \(modelText) · No recording saved for \(role.name) yet")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var playbackCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let activeRecording {
                if recordingsForVoice.count > 1 {
                    Picker("Recording take", selection: $selectedRecordingID) {
                        ForEach(Array(recordingsForVoice.enumerated()), id: \.element.id) { index, item in
                            Text(takeLabel(item, index: index, total: recordingsForVoice.count))
                                .tag(Optional(item.id))
                        }
                    }
                    .controlSize(.small)
                }
                HStack(spacing: 10) {
                    let playingThis = player.isPlaying && player.activeRecordingID == activeRecording.id
                    Button(playingThis ? "Pause" : "Play", systemImage: playingThis ? "pause.fill" : "play.fill") {
                        onPlayToggle(activeRecording)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(StudioStyle.actionTint)
                    Slider(
                        value: Binding(
                            get: { player.activeRecordingID == activeRecording.id ? player.currentTime : 0 },
                            set: { if player.activeRecordingID == activeRecording.id { player.seek(to: $0) } }
                        ),
                        in: 0 ... max(0.01, activeRecording.audioFormat.durationSeconds)
                    )
                    .disabled(player.activeRecordingID != activeRecording.id)
                    .accessibilityLabel("Playback position")
                    Text(timeLabel(for: activeRecording))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
                HStack(spacing: 10) {
                    Toggle("Matched level (−16 LUFS)", isOn: $player.matchedLevelEnabled)
                        .controlSize(.small)
                    let gain = VoiceLoudnessMatcher.gainDB(for: activeRecording.audioFormat)
                    if player.matchedLevelEnabled {
                        Text(VoiceLoudnessMatcher.formattedGain(gain))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let lufs = activeRecording.audioFormat.integratedLUFS {
                        Text(String(format: "· source %.1f LUFS", lufs))
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            } else {
                Text("Audition this voice below or import a local recording to play and compare at matched levels.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 8) {
                Button("← Previous") { onStep(-1) }
                    .disabled(!canStep)
                Button("Next voice →") { onStep(1) }
                    .disabled(!canStep)
                Toggle("Auto-play", isOn: $autoplay)
                    .toggleStyle(.button)
                Spacer()
            }
            if let playerError = player.errorMessage {
                StudioNotice(playerError, symbol: "exclamationmark.triangle")
            }
        }
        .padding(12)
        .background(.background, in: RoundedRectangle(cornerRadius: 8))
    }

    private var decisionControls: some View {
        VStack(alignment: .leading, spacing: 8) {
            // A long role name stacks the buttons instead of cutting their words off.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { decisionButtons }
                VStack(alignment: .leading, spacing: 8) { decisionButtons }
            }
            if let chosen = casting.chosenVoice, let approved = casting.approvedRecording,
               chosen.provider != approved.provider || chosen.voiceID != approved.voiceID {
                Text(
                    "Chosen voice is \(chosen.label); approved performance is "
                        + "\(approved.provider.displayName) · \(approved.voiceID)."
                )
                .font(.caption)
                .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder private var decisionButtons: some View {
        Button(
            isShortlisted ? "★ Shortlisted for \(role.name)" : "☆ Shortlist for \(role.name)",
            action: onToggleShortlist
        )
        .disabled(readOnly)
        Button(
            isChosenVoice ? "Chosen voice ✓" : "Choose voice for \(role.name)",
            action: onToggleChosenVoice
        )
        .buttonStyle(.bordered)
        .disabled(readOnly)
        if let activeRecording {
            Button(isApprovedRecording ? "Approved performance ✓" : "Approve performance") {
                onToggleApprovedPerformance(activeRecording)
            }
            .buttonStyle(.borderedProminent)
            .tint(isApprovedRecording ? .green : StudioStyle.actionTint)
            .disabled(readOnly)
        }
    }

    private var scriptAndAuditionSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Audition lines & direction").font(.headline)
                Spacer()
                TextField("Lang", text: $languageText)
                    .textFieldStyle(.roundedBorder)
                    .frame(width: 56)
                    .disabled(readOnly || auditioning)
                    .accessibilityLabel("Language code")
                if scriptModified {
                    Button("Save lines & direction", action: onSaveScript)
                        .controlSize(.small)
                        .disabled(readOnly || auditioning)
                }
            }
            Text("Lines (one per line)")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $linesText)
                .font(.body)
                .frame(minHeight: 74, maxHeight: 110)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .disabled(readOnly || auditioning)
                .accessibilityLabel("Audition lines")
            Text("Direction")
                .font(.caption)
                .foregroundStyle(.secondary)
            TextEditor(text: $directionText)
                .font(.body)
                .frame(minHeight: 62, maxHeight: 96)
                .overlay(RoundedRectangle(cornerRadius: 5).stroke(.quaternary))
                .disabled(readOnly || auditioning)
                .accessibilityLabel("Voice direction")
            if let limits = selectedVoice.provider.limits {
                Text(limits).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            auditionActionBar
        }
    }

    @ViewBuilder private var auditionActionBar: some View {
        if selectedVoice.provider == .local {
            Text("Local voices are imported from audio files on this Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
        } else if session.demoMode {
            StudioNotice("Demo mode is offline. Provider auditions are disabled and no accounts are accessed.")
        } else if readOnly {
            StudioNotice("This production is read-only. Playback and export stay available.")
        } else if !hasProviderKey {
            HStack(spacing: 10) {
                Text("Connect your \(selectedVoice.provider.displayName) API key to audition live.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                FilmSetupButton(
                    session: session,
                    operation: .picture,
                    voice: selectedVoice.provider,
                    label: "Connect \(selectedVoice.provider.displayName)…",
                    onReturn: onRefreshKeys
                )
            }
        } else {
            HStack(spacing: 10) {
                let model = selectedVoice.provider.requestedModel ?? ""
                Button(
                    auditioning
                        ? "Auditioning \(selectedVoice.voiceID)…"
                        : "Audition \(selectedVoice.voiceID) with \(selectedVoice.provider.displayName)"
                ) {
                    onAudition()
                }
                .buttonStyle(.borderedProminent)
                .tint(StudioStyle.actionTint)
                .disabled(auditioning || parsedLines.isEmpty)
                if auditioning {
                    ProgressView().controlSize(.small)
                    Button("Cancel", action: onCancelAudition)
                } else {
                    Text(model + priceText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var priceText: String {
        guard let mostUSD else { return "" }
        if mostUSD < 0.01 { return " · under \(StudioMoney.format(0.01))" }
        return selectedVoice.provider.price?.isExact == true
            ? " · \(StudioMoney.format(mostUSD))"
            : " · up to \(StudioMoney.format(mostUSD)), usually far less"
    }

    private func metadataDisclosure(_ record: VoiceAuditionRecord) -> some View {
        DisclosureGroup("Recording metadata & portable asset") {
            VStack(alignment: .leading, spacing: 8) {
                Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 4) {
                    fact("Provider", record.provider.displayName)
                    fact("Voice ID", record.voiceID)
                    fact("Requested model", record.requestedModel)
                    fact("Returned model", record.returnedModel ?? "Not reported")
                    fact("API version", record.apiVersion)
                    fact("Language", record.language)
                    fact("Recorded", record.recordedAt.formatted(date: .abbreviated, time: .shortened))
                    fact(
                        "Audio format",
                        "\(record.audioFormat.codecName) · \(record.audioFormat.sampleRate) Hz · "
                            + "\(record.audioFormat.channels) ch · "
                            + String(format: "%.2f s", record.audioFormat.durationSeconds)
                    )
                    fact("SHA-256", record.sha256)
                    if let transcript = record.modelTranscript, !transcript.isEmpty {
                        fact("Model transcript", transcript)
                    }
                }
                .font(.caption)
                if !record.lines.isEmpty {
                    Text("Recorded lines: " + record.lines.joined(separator: " / "))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                if !record.direction.isEmpty {
                    Text("Recorded direction: \(record.direction)")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
                HStack(spacing: 10) {
                    Button("Export recording & JSON…") { onExportRecording(record) }
                        .controlSize(.small)
                    Button("Delete recording", role: .destructive) { onDeleteRecording(record) }
                        .controlSize(.small)
                        .disabled(readOnly)
                }
            }
            .padding(.top, 6)
        }
    }

    private func fact(_ label: String, _ value: String) -> some View {
        GridRow {
            Text(label).foregroundStyle(.secondary)
            Text(value).textSelection(.enabled)
        }
    }

    private var scriptModified: Bool {
        parsedLines != casting.lines
            || directionText.trimmingCharacters(in: .whitespacesAndNewlines) != casting.direction
            || languageText.trimmingCharacters(in: .whitespacesAndNewlines) != casting.language
    }

    private func recordingSummaryLine(_ record: VoiceAuditionRecord) -> String {
        let dur = String(format: "%.1f s", record.audioFormat.durationSeconds)
        return "\(record.effectiveModelLabel) · \(record.apiVersion) · \(dur) · \(record.audioFormat.sampleRate) Hz"
    }

    private func takeLabel(_ record: VoiceAuditionRecord, index: Int, total: Int) -> String {
        let number = total - index
        let time = record.recordedAt.formatted(date: .abbreviated, time: .shortened)
        return "Take \(number) · \(time) · \(String(format: "%.1f s", record.audioFormat.durationSeconds))"
    }

    private func timeLabel(for record: VoiceAuditionRecord) -> String {
        let elapsed = player.activeRecordingID == record.id ? player.currentTime : 0
        return String(format: "%.1f / %.1f s", elapsed, record.audioFormat.durationSeconds)
    }
}
