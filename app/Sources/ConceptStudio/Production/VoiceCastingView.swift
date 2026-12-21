import ConceptCore
import SwiftUI

struct VoiceCastingView: View {
    @Bindable var session: StudioSession
    let project: ProductionProject
    @Binding var selectedRoleID: UUID?
    let onClose: () -> Void
    var transport: any HTTPTransport = URLSessionTransport(timeout: 95)
    var realtimeTransport: any VoiceRealtimeTransport = URLSessionRealtimeTransport()

    @State private var player = VoiceCastingPlayer()
    @State private var selectedVoice: VoiceCatalogEntry = VoiceCatalog.builtIn[0]
    @State private var selectedRecordingID: UUID?
    @State private var searchText = ""
    @State private var providerFilter: VoiceProviderFilter = .all
    @State private var shortlistedOnly = false
    @State private var recordedOnly = false
    @State private var autoplay = false
    @State private var linesText = ""
    @State private var directionText = ""
    @State private var languageText = "en"
    @State private var availableProviders: Set<VoiceCastingProvider> = []
    @State private var auditionTask: Task<Void, Never>?
    @State private var importTask: Task<Void, Never>?
    @State private var statusMessage = ""
    @State private var errorText = ""
    @State private var addingCharacter = false

    private var currentProject: ProductionProject {
        session.production?.id == project.id ? (session.production ?? project) : project
    }

    private var roles: [ProductionAsset] {
        let characters = currentProject.characterAssets
        let extraWithCasting = currentProject.assets.filter { $0.role != .character && $0.voiceCasting != nil }
        return characters + extraWithCasting
    }

    private var selectedRole: ProductionAsset? {
        if let selectedRoleID, let match = roles.first(where: { $0.id == selectedRoleID }) { return match }
        return roles.first
    }

    private var casting: CharacterVoiceCasting {
        selectedRole?.voiceCasting ?? CharacterVoiceCasting()
    }

    private var allVoices: [VoiceCatalogEntry] {
        casting.availableVoices()
    }

    private var visibleVoices: [VoiceCatalogEntry] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return allVoices.filter { entry in
            guard providerFilter.matches(entry.provider) else { return false }
            if shortlistedOnly, !casting.isShortlisted(provider: entry.provider, voiceID: entry.voiceID) {
                return false
            }
            if recordedOnly, casting.recordings(for: entry).isEmpty {
                return false
            }
            if !query.isEmpty {
                let matchesVoice = entry.voiceID.lowercased().contains(query)
                let matchesProvider = entry.provider.displayName.lowercased().contains(query)
                if !matchesVoice, !matchesProvider { return false }
            }
            return true
        }
    }

    private var recordingsForSelectedVoice: [VoiceAuditionRecord] {
        casting.recordings(for: selectedVoice)
    }

    private var activeRecording: VoiceAuditionRecord? {
        if let selectedRecordingID,
           let match = recordingsForSelectedVoice.first(where: { $0.id == selectedRecordingID }) {
            return match
        }
        return recordingsForSelectedVoice.first
    }

    private var readOnly: Bool {
        !currentProject.isWritable
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            headerBar
            roleBar
            if !statusMessage.isEmpty {
                Label(statusMessage, systemImage: "checkmark.circle")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }
            if !errorText.isEmpty {
                StudioNotice(errorText, symbol: "exclamationmark.triangle")
            }
            if let role = selectedRole {
                HStack(alignment: .top, spacing: 16) {
                    VoiceCastingAuditionDesk(
                        session: session,
                        role: role,
                        casting: casting,
                        selectedVoice: selectedVoice,
                        recordingsForVoice: recordingsForSelectedVoice,
                        activeRecording: activeRecording,
                        canStep: !visibleVoices.isEmpty
                            && !(visibleVoices.count == 1 && visibleVoices[0] == selectedVoice),
                        readOnly: readOnly,
                        auditioning: auditionTask != nil,
                        hasProviderKey: availableProviders.contains(selectedVoice.provider),
                        player: player,
                        selectedRecordingID: $selectedRecordingID,
                        autoplay: $autoplay,
                        linesText: $linesText,
                        directionText: $directionText,
                        languageText: $languageText,
                        onPlayToggle: { togglePlay($0) },
                        onStep: { stepVoice(by: $0, forcePlay: true) },
                        onToggleShortlist: { toggleShortlist(selectedVoice) },
                        onToggleChosenVoice: { toggleChosenVoice(selectedVoice) },
                        onToggleApprovedPerformance: { toggleApprovedPerformance($0) },
                        onSaveScript: saveScript,
                        onAudition: { auditionSelectedVoice(role: role) },
                        onCancelAudition: { auditionTask?.cancel() },
                        onExportRecording: { exportRecording($0, role: role) },
                        onDeleteRecording: { deleteRecording($0, role: role) },
                        onRefreshKeys: refreshProviders
                    )
                    .frame(minWidth: 400, maxWidth: .infinity, maxHeight: .infinity)

                    VoiceCastingBrowser(
                        roleName: role.name,
                        casting: casting,
                        allVoices: allVoices,
                        visibleVoices: visibleVoices,
                        selectedVoice: selectedVoice,
                        playingRecordingID: player.isPlaying ? player.activeRecordingID : nil,
                        readOnly: readOnly,
                        searchText: $searchText,
                        providerFilter: $providerFilter,
                        shortlistedOnly: $shortlistedOnly,
                        recordedOnly: $recordedOnly,
                        onSelect: { selectVoice($0, autoStartPlayback: true) },
                        onToggleShortlist: { toggleShortlist($0) }
                    )
                    .frame(minWidth: 300, idealWidth: 350, maxWidth: 410, maxHeight: .infinity)
                }
            } else {
                ContentUnavailableView {
                    Label("Add a character to start casting", systemImage: "person.wave.2")
                } description: {
                    Text("Voice casting attaches auditions, shortlists, chosen voices and approved readings to "
                        + "characters in Cast & World.")
                } actions: {
                    Button("Add character…") { addingCharacter = true }
                        .buttonStyle(.borderedProminent)
                        .tint(StudioStyle.actionTint)
                        .disabled(readOnly)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(20)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onAppear {
            configurePlayerCallback()
            refreshProviders()
            syncForCurrentRole(resetVoice: true)
        }
        .onDisappear {
            auditionTask?.cancel()
            importTask?.cancel()
            player.stop()
        }
        .onChange(of: selectedRole?.id) { _, _ in
            player.stop()
            syncForCurrentRole(resetVoice: true)
        }
        .onChange(of: session.providerCredentialRevision) { _, _ in
            refreshProviders()
        }
        .onChange(of: session.demoMode) { _, _ in
            refreshProviders()
        }
        .sheet(isPresented: $addingCharacter) {
            CastAssetEditor(session: session) { created in
                selectedRoleID = created.id
            }
        }
    }

    private var headerBar: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Voice casting").font(.title2.weight(.bold)).accessibilityAddTraits(.isHeader)
                Text("Audition lines, compare at matched loudness, shortlist per role, and keep portable originals.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            if let role = selectedRole {
                Button("Import…", systemImage: "square.and.arrow.down") { importLocalFiles(for: role) }
                    .disabled(readOnly || auditionTask != nil || importTask != nil)
                Menu("Export…", systemImage: "square.and.arrow.up") {
                    if let activeRecording {
                        Button("Export selected recording & JSON…") { exportRecording(activeRecording, role: role) }
                    }
                    Button("Export \(role.name) cast & shortlist…") { exportRoleBundle(role: role) }
                        .disabled(casting.recordings.isEmpty && casting.chosenVoice == nil)
                }
            }
            Button("Back to Cast & World", action: onClose)
        }
    }

    private var roleBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(roles) { role in
                    let isSelected = role.id == selectedRole?.id
                    let roleCasting = role.voiceCasting
                    Button {
                        selectedRoleID = role.id
                    } label: {
                        HStack(spacing: 6) {
                            Text(role.name).font(.callout.weight(isSelected ? .semibold : .regular))
                            if let chosen = roleCasting?.chosenVoice {
                                Text("· \(chosen.voiceID)")
                                    .font(.caption)
                                    .foregroundStyle(isSelected ? .primary : .secondary)
                            }
                            if roleCasting?.approvedRecording != nil {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.green)
                            }
                        }
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(
                            isSelected ? StudioStyle.accent.opacity(0.18) : Color.secondary.opacity(0.1),
                            in: Capsule()
                        )
                    }
                    .buttonStyle(.plain)
                }
                Button("Add character…", systemImage: "plus") { addingCharacter = true }
                    .controlSize(.small)
                    .disabled(readOnly)
            }
        }
    }
}

private extension VoiceCastingView {
    func configurePlayerCallback() {
        player.onPlaybackFinished = { _ in
            guard autoplay else { return }
            advanceAutoplay()
        }
    }

    func refreshProviders() {
        guard !session.demoMode else {
            availableProviders = []
            return
        }
        let client = VoiceCastingClient(
            keys: session.keyStore,
            transport: transport,
            realtimeTransport: realtimeTransport
        )
        availableProviders = Set((try? client.availableProviders()) ?? [])
    }

    func syncForCurrentRole(resetVoice: Bool) {
        errorText = ""
        statusMessage = ""
        guard let role = selectedRole else { return }
        if selectedRoleID != role.id { selectedRoleID = role.id }
        let roleCasting = role.voiceCasting ?? CharacterVoiceCasting()
        linesText = roleCasting.lines.joined(separator: "\n")
        directionText = roleCasting.direction
        languageText = roleCasting.language
        if resetVoice {
            if let approved = roleCasting.approvedRecording {
                selectedVoice = VoiceCatalogEntry(provider: approved.provider, voiceID: approved.voiceID)
                selectedRecordingID = approved.id
            } else if let chosen = roleCasting.chosenVoice {
                selectedVoice = VoiceCatalogEntry(provider: chosen.provider, voiceID: chosen.voiceID)
                selectedRecordingID = roleCasting.recordings(for: selectedVoice).first?.id
            } else if let firstRec = roleCasting.recordings.first {
                selectedVoice = VoiceCatalogEntry(provider: firstRec.provider, voiceID: firstRec.voiceID)
                selectedRecordingID = firstRec.id
            } else if let first = allVoices.first {
                selectedVoice = first
                selectedRecordingID = nil
            }
        } else {
            selectedRecordingID = recordingsForSelectedVoice.first?.id
        }
    }

    func selectVoice(_ entry: VoiceCatalogEntry, autoStartPlayback: Bool) {
        let wasPlaying = player.isPlaying
        selectedVoice = entry
        let latest = casting.recordings(for: entry).first
        selectedRecordingID = latest?.id
        if let latest, autoStartPlayback || wasPlaying {
            play(latest)
        } else {
            player.stop()
        }
    }

    func togglePlay(_ record: VoiceAuditionRecord) {
        errorText = ""
        do {
            let url = try record.verifiedSource(in: currentProject.directory)
            player.togglePlayPause(url: url, recordingID: record.id, audioFormat: record.audioFormat)
        } catch {
            errorText = StudioSession.describe(error)
        }
    }

    func play(_ record: VoiceAuditionRecord) {
        errorText = ""
        do {
            let url = try record.verifiedSource(in: currentProject.directory)
            player.play(url: url, recordingID: record.id, audioFormat: record.audioFormat)
        } catch {
            errorText = StudioSession.describe(error)
        }
    }

    func stepVoice(by offset: Int, forcePlay: Bool) {
        let list = visibleVoices
        guard !list.isEmpty else { return }
        if let currentIndex = list.firstIndex(of: selectedVoice) {
            let nextIndex = (currentIndex + list.count + offset) % list.count
            selectVoice(list[nextIndex], autoStartPlayback: forcePlay)
        } else {
            selectVoice(offset >= 0 ? list[0] : list[list.count - 1], autoStartPlayback: forcePlay)
        }
    }

    func advanceAutoplay() {
        let list = visibleVoices
        guard let currentIndex = list.firstIndex(of: selectedVoice) else { return }
        for nextIndex in (currentIndex + 1) ..< list.count {
            let candidate = list[nextIndex]
            if let record = casting.recordings(for: candidate).first {
                selectedVoice = candidate
                selectedRecordingID = record.id
                play(record)
                return
            }
        }
    }

    func mutateProject(_ change: (inout ProductionProject) throws -> Void) {
        guard var updated = session.production, updated.id == currentProject.id else { return }
        errorText = ""
        do {
            try change(&updated)
            session.production = updated
        } catch {
            errorText = StudioSession.describe(error)
        }
    }

    func saveScript() {
        guard let role = selectedRole else { return }
        let lines = linesText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let direction = directionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = languageText.trimmingCharacters(in: .whitespacesAndNewlines)
        mutateProject { try $0.saveVoiceAuditionScript(
            lines: lines,
            direction: direction,
            language: language,
            for: role.id
        ) }
        statusMessage = "Saved audition lines and direction for \(role.name)."
    }

    func toggleShortlist(_ entry: VoiceCatalogEntry) {
        guard let role = selectedRole else { return }
        mutateProject { try $0.toggleVoiceShortlist(entry, for: role.id) }
    }

    func toggleChosenVoice(_ entry: VoiceCatalogEntry) {
        guard let role = selectedRole else { return }
        let alreadyChosen = casting.isChosen(provider: entry.provider, voiceID: entry.voiceID)
        let choice = alreadyChosen ? nil : VoiceChoice(
            provider: entry.provider,
            voiceID: entry.voiceID,
            chosenAt: Date()
        )
        mutateProject { try $0.setChosenVoice(choice, for: role.id) }
        statusMessage = alreadyChosen
            ? "Cleared chosen voice for \(role.name)."
            : "Set \(entry.provider.displayName) · \(entry.voiceID) as chosen voice for \(role.name)."
    }

    func toggleApprovedPerformance(_ record: VoiceAuditionRecord) {
        guard let role = selectedRole else { return }
        let alreadyApproved = casting.approvedRecordingID == record.id
        mutateProject { try $0.setApprovedVoicePerformance(alreadyApproved ? nil : record.id, for: role.id) }
        statusMessage = alreadyApproved
            ? "Cleared approved performance for \(role.name)."
            : "Approved \(record.provider.displayName) · \(record.voiceID) performance for \(role.name)."
    }

    func auditionSelectedVoice(role: ProductionAsset) {
        guard auditionTask == nil, !readOnly, !session.demoMode else { return }
        let lines = linesText
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let direction = directionText.trimmingCharacters(in: .whitespacesAndNewlines)
        let language = languageText.trimmingCharacters(in: .whitespacesAndNewlines)
        let request = VoiceAuditionRequest(
            provider: selectedVoice.provider,
            voiceID: selectedVoice.voiceID,
            lines: lines,
            direction: direction,
            language: language.isEmpty ? "en" : language
        )
        let client = VoiceCastingClient(
            keys: session.keyStore,
            transport: transport,
            realtimeTransport: realtimeTransport
        )
        let expectedProjectID = currentProject.id
        let roleID = role.id
        errorText = ""
        statusMessage = ""
        auditionTask = Task {
            defer { auditionTask = nil }
            do {
                let result = try await client.audition(request)
                try Task.checkCancellation()
                let measured = try await measureAudioData(result.audioData, ext: result.audioFormat.fileExtension)
                try Task.checkCancellation()
                guard var updated = session.production,
                      updated.id == expectedProjectID,
                      updated.assets.contains(where: { $0.id == roleID }) else { return }
                let saved = try updated.saveVoiceAudition(result, measuredFormat: measured, for: roleID)
                session.production = updated
                if selectedRole?.id == roleID { selectedRecordingID = saved.id }
                statusMessage = "Recorded \(saved.provider.displayName) · \(saved.voiceID) "
                    + "(\(saved.effectiveModelLabel))."
            } catch is CancellationError {
                statusMessage = "Audition cancelled."
            } catch {
                errorText = StudioSession.describe(error)
            }
        }
    }

    func measureAudioData(_ data: Data, ext: String) async throws -> VoiceAudioMetadata {
        let temp = FileManager.default.temporaryDirectory
            .appendingPathComponent("voice-casting-\(UUID().uuidString).\(ext)")
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .atomic)
        return try await VoiceAudioInspector.inspect(url: temp)
    }

    func deleteRecording(_ record: VoiceAuditionRecord, role: ProductionAsset) {
        if player.activeRecordingID == record.id { player.stop() }
        mutateProject { try $0.removeVoiceRecording(record.id, from: role.id) }
        selectedRecordingID = recordingsForSelectedVoice.first?.id
        statusMessage = "Removed recording for \(record.voiceID)."
    }

    func importLocalFiles(for role: ProductionAsset) {
        guard importTask == nil, !readOnly else { return }
        let urls = ProjectAccess.chooseVoiceImports()
        guard !urls.isEmpty else { return }
        errorText = ""
        statusMessage = ""
        let grantedFolders: [URL]
        do {
            grantedFolders = try VoiceCastingTransfer.requestFolderGrantsIfNeeded(for: urls)
        } catch is CancellationError {
            statusMessage = "Import cancelled."
            return
        } catch {
            errorText = StudioSession.describe(error)
            return
        }
        let defaults = VoiceCastingTransfer.ImportDefaults(
            provider: .local,
            voiceID: "",
            lines: linesText
                .components(separatedBy: .newlines)
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty },
            direction: directionText.trimmingCharacters(in: .whitespacesAndNewlines),
            language: languageText.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        let expectedProjectID = currentProject.id
        let roleID = role.id
        let roleName = role.name
        importTask = Task {
            defer { importTask = nil }
            do {
                let prepared = try await VoiceCastingTransfer.prepareFiles(
                    urls,
                    roleName: roleName,
                    defaults: defaults,
                    grantedFolders: grantedFolders
                )
                try Task.checkCancellation()
                guard var live = session.production,
                      live.id == expectedProjectID,
                      live.assets.contains(where: { $0.id == roleID }) else { return }
                var imported: [VoiceAuditionRecord] = []
                var restoredChoice: VoiceChoice?
                for batch in prepared {
                    let applied = try VoiceCastingTransfer.apply(batch, to: &live, assetID: roleID)
                    imported += applied.recordings
                    if let choice = applied.chosenVoice { restoredChoice = choice }
                }
                session.production = live
                if selectedRole?.id == roleID {
                    if let last = imported.last {
                        selectedVoice = VoiceCatalogEntry(provider: last.provider, voiceID: last.voiceID)
                        selectedRecordingID = last.id
                    } else if let choice = restoredChoice {
                        selectedVoice = VoiceCatalogEntry(provider: choice.provider, voiceID: choice.voiceID)
                        selectedRecordingID = nil
                    }
                }
                statusMessage = importStatusMessage(
                    recordingCount: imported.count,
                    restoredChoice: restoredChoice,
                    roleName: roleName
                )
            } catch is CancellationError {
                statusMessage = "Import cancelled."
            } catch {
                errorText = StudioSession.describe(error)
            }
        }
    }

    func importStatusMessage(recordingCount: Int, restoredChoice: VoiceChoice?, roleName: String) -> String {
        if recordingCount == 1 { return "Imported 1 voice recording for \(roleName)." }
        if recordingCount > 1 { return "Imported \(recordingCount) voice recordings for \(roleName)." }
        if let choice = restoredChoice { return "Imported chosen voice \(choice.label) for \(roleName)." }
        return "Imported casting settings for \(roleName)."
    }

    func exportRecording(_ record: VoiceAuditionRecord, role: ProductionAsset) {
        guard let folder = ProjectAccess.chooseFolder(prompt: "Export recording") else { return }
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        errorText = ""
        do {
            let exported = try VoiceCastingTransfer.exportRecording(
                record,
                asset: role,
                productionName: currentProject.name,
                from: currentProject.directory,
                to: folder
            )
            statusMessage = "Exported \(exported.audioURL.lastPathComponent) and metadata JSON."
        } catch {
            errorText = StudioSession.describe(error)
        }
    }

    func exportRoleBundle(role: ProductionAsset) {
        guard let folder = ProjectAccess.chooseFolder(prompt: "Export voice cast") else { return }
        let accessed = folder.startAccessingSecurityScopedResource()
        defer { if accessed { folder.stopAccessingSecurityScopedResource() } }
        errorText = ""
        do {
            let bundle = try VoiceCastingTransfer.exportRoleBundle(
                asset: role,
                productionName: currentProject.name,
                from: currentProject.directory,
                to: folder
            )
            statusMessage = "Exported \(bundle.lastPathComponent) and original recordings."
        } catch {
            errorText = StudioSession.describe(error)
        }
    }
}
