import Foundation
import SwiftUI

/// Who a name in the script is in Cast & World, and what their approved performance says.
struct ScreenplayVoice {
    let speaker: String
    let character: ProductionAsset
    /// The whole film has one approved performance for each character. It may be of another line.
    let approved: VoiceAuditionRecord?
    let saysTheseWords: Bool

    var chosen: VoiceChoice? {
        character.voiceCasting?.chosenVoice
    }
}

extension ProductionProject {
    /// Nil until the director has said who the speaker is, and after that character has left Cast & World.
    func voice(of speaker: String, saying words: [String], in screenplay: ProductionScreenplay) -> ScreenplayVoice? {
        guard let id = screenplay.record.speakers[speaker],
              let character = characterAssets.first(where: { $0.id == id }) else { return nil }
        let approved = character.voiceCasting?.approvedRecording
        let recorded = approved.map { Self.spoken($0.lines) } ?? ""
        let wanted = Self.spoken(words)
        return ScreenplayVoice(
            speaker: speaker, character: character, approved: approved,
            saysTheseWords: !wanted.isEmpty && " \(recorded) ".contains(" \(wanted) ")
        )
    }

    /// The words alone. Emphasis, punctuation and line breaks are on the page and not in the voice.
    private static func spoken(_ lines: [String]) -> String {
        lines.joined(separator: " ").replacing("’", with: "'").lowercased()
            .split { !$0.isLetter && !$0.isNumber && $0 != "'" }.joined(separator: " ")
    }
}

extension Screenplay {
    /// The words said in these passages, without the names and how they are said.
    func lines(in selection: ClosedRange<Int>) -> [String] {
        passages[selection].filter { $0.kind == .dialogue || $0.kind == .lyric }.map(\.text)
    }

    /// The one person these passages belong to.
    func speaker(of selection: ClosedRange<Int>) -> String? {
        guard let speaker = passages[selection.lowerBound].speaker else { return nil }
        return passages[selection].allSatisfy { $0.speaker == speaker } ? speaker : nil
    }
}

extension StudioSession {
    func openVoiceCasting(of character: UUID) {
        castSelection = character
        screenplay.openVoices()
        selectCast()
    }
}

/// Beside a line of dialogue: the character, their approved performance and the way to Voice casting.
struct ScreenplayVoiceSection: View {
    let session: StudioSession
    let project: ProductionProject
    let screenplay: ProductionScreenplay
    let speaker: String
    let words: [String]
    @State private var player = VoiceCastingPlayer()

    var body: some View {
        let voice = project.voice(of: speaker, saying: words, in: screenplay)
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            HStack(alignment: .firstTextBaseline) {
                Text(voice.map { "\($0.character.name)’s voice" } ?? "Voice").font(.callout.weight(.semibold))
                Spacer(minLength: 6)
                if voice != nil { characters("Change") }
            }
            if let voice {
                performance(voice)
                Button("Voice casting…") { session.openVoiceCasting(of: voice.character.id) }
            } else if project.characterAssets.isEmpty {
                Text("Add \(speaker) to Cast & World to cast a voice.").font(.callout)
                    .foregroundStyle(StudioStyle.supportingText)
            } else { characters("Who is \(speaker)?") }
        }
        .onDisappear { player.stop() }
        .onChange(of: voice?.approved?.id) { player.stop() }
    }

    private func characters(_ title: String) -> some View {
        Menu(title) {
            ForEach(project.characterAssets) { character in
                Button(character.name) { session.editScreenplay { $0.cast(speaker, as: character.id) } }
            }
        }.fixedSize().disabled(!project.isWritable)
            .help("Say who \(speaker) is in Cast & World. Every line of theirs then finds the same voice.")
    }

    @ViewBuilder private func performance(_ voice: ScreenplayVoice) -> some View {
        if let recording = voice.approved {
            let playing = player.isPlaying && player.activeRecordingID == recording.id
            Button(
                playing ? "Pause" : "Play approved performance", systemImage: playing ? "pause.fill" : "play.fill"
            ) { play(recording) }
            Text(voice.saysTheseWords ? "It says this line." : "It says another line: “\(recording.lines.first ?? "")”")
                .font(.caption).foregroundStyle(StudioStyle.supportingText).lineLimit(3)
            if let problem = player.errorMessage {
                Text(problem).font(.caption).foregroundStyle(InstantPrint.attentionText)
            }
        } else {
            Text(voice.chosen == nil ? "No voice chosen yet." : "A voice is chosen, but no performance is approved.")
                .font(.callout).foregroundStyle(StudioStyle.supportingText)
        }
    }

    private func play(_ recording: VoiceAuditionRecord) {
        do {
            try player.togglePlayPause(
                url: recording.verifiedSource(in: project.directory), recordingID: recording.id,
                audioFormat: recording.audioFormat
            )
        } catch { session.errorMessage = StudioSession.describe(error) }
    }
}
