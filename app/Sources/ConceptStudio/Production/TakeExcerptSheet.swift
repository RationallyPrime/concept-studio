import AVKit
import PrevisCore
import ShotsMedia
import SwiftUI

/// Saves part of the take in view as its own Cast & World asset.
struct TakeExcerptButton: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: SceneID
    let take: TakeRecord?
    let name: String
    let clock: TakeReviewClock
    @State private var saving = false

    var body: some View {
        Button("Save a part…") {
            clock.pause()
            saving = true
        }
        .disabled(take == nil)
        .help("Save a still, the movement or the sound from this take to Cast & World")
        .sheet(isPresented: $saving) {
            if let take {
                TakeExcerptSheet(
                    session: session, project: project, sceneID: sceneID, take: take, name: name,
                    frame: clock.frame, marked: clock.marked.lowerBound ... max(
                        clock.marked.lowerBound,
                        clock.marked.upperBound - 1
                    ),
                    audioTrack: clock.audible.flatMap { $0.reel == take.id ? $0.index : nil } ?? 0
                )
            }
        }
    }
}

struct TakeExcerptSheet: View {
    let session: StudioSession
    let project: ProductionProject
    let sceneID: SceneID
    let take: TakeRecord
    let frame: Int
    let marked: ClosedRange<Int>
    let audioTrack: Int
    @Environment(\.dismiss) private var dismiss
    @State private var kind = TakeExcerpt.Kind.still
    @State private var role = ReferenceAssetRole.character
    @State private var name: String
    @State private var notes = ""
    @State private var errorText = ""
    @State private var task: Task<Void, Never>?

    init(
        session: StudioSession, project: ProductionProject, sceneID: SceneID, take: TakeRecord, name: String,
        frame: Int, marked: ClosedRange<Int>, audioTrack: Int
    ) {
        self.session = session
        self.project = project
        self.sceneID = sceneID
        self.take = take
        self.frame = frame
        self.marked = marked
        self.audioTrack = audioTrack
        _name = State(initialValue: name)
    }

    private var frames: ClosedRange<Int> {
        kind == .still ? frame ... frame : marked
    }

    private var rangeText: String {
        let start = TakeReviewTransport.timecode(frames.lowerBound)
        if kind == .still { return "The frame at \(start)." }
        let end = TakeReviewTransport.timecode(frames.upperBound)
        return "\(frames.count) frames, \(start) to \(end)."
            + (kind == .movement ? " The take’s sound is left out." : " The picture is left out.")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Save to Cast & World").font(.title2.weight(.semibold)).accessibilityAddTraits(.isHeader)
            Picker("Source", selection: $kind) {
                ForEach(TakeExcerpt.Kind.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }.pickerStyle(.segmented).labelsHidden()
            Text(rangeText).font(.callout).foregroundStyle(.secondary)
            TextField("Name", text: $name)
            if kind.roles.count > 1 {
                Picker("Role", selection: $role) {
                    ForEach(kind.roles) { Text($0.title).tag($0) }
                }
            }
            TextField("Description (optional)", text: $notes, axis: .vertical).lineLimit(2 ... 4)
            Text("It is saved in this project only. Build a RefPack from it in Cast & World when you want to use it.")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !errorText.isEmpty { StudioNotice(errorText, symbol: "exclamationmark.triangle") }
            HStack {
                Button("Cancel") { task?.cancel(); dismiss() }.keyboardShortcut(.cancelAction)
                Spacer()
                if task != nil { ProgressView().controlSize(.small) }
                Button("Save") { save() }.keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    .disabled(task != nil || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24).frame(width: 440)
        .onChange(of: kind) { _, kind in role = kind.roles[0] }
        .onDisappear { task?.cancel() }
    }

    private func save() {
        errorText = ""
        let title = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let description = notes.trimmingCharacters(in: .whitespacesAndNewlines)
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("excerpt-\(UUID().uuidString)")
        task = Task {
            defer { task = nil; try? FileManager.default.removeItem(at: folder) }
            do {
                let (file, excerpt) = try await project.extract(
                    kind, from: take, sceneID: sceneID, frames: frames, audioTrack: audioTrack, into: folder
                )
                try Task.checkCancellation()
                guard var current = session.production, current.id == project.id else { return }
                try current.saveExcerpt(file, excerpt, name: title, role: role, description: description)
                session.production = current
                session.message = "Saved \(title) in Cast & World."
                dismiss()
            } catch {
                if !Task.isCancelled { errorText = StudioSession.describe(error) }
            }
        }
    }
}

/// The clip an asset was saved with, and the take it came from.
struct CastClipPrint: View {
    let clip: ProductionClip
    let project: ProductionProject
    @State private var player: AVPlayer?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(clip.excerpt.kind == .sound ? "Sound from a take" : "Movement from a take").font(.headline)
            Text(origin).font(.callout).foregroundStyle(.secondary)
            if let player {
                VideoPlayer(player: player).frame(width: 320, height: clip.excerpt.kind == .sound ? 44 : 180)
            } else {
                Text("The saved clip is missing. Save it from Take review again.").font(.callout)
            }
        }
        .task(id: clip.path) {
            player = (try? clip.source(in: project.directory)).map { AVPlayer(url: $0) }
        }
        .onDisappear { player?.pause() }
    }

    private var origin: String {
        let scene = project.scenes.first { $0.id == clip.excerpt.sceneID }
        let shot = scene?.shots.first { $0.id == clip.excerpt.shotID }
        let place = [scene?.name, shot?.name].compactMap(\.self).joined(separator: " · ")
        return (place.isEmpty ? "A shot no longer in this project" : place) + " · " + clip.excerpt.rangeLabel
    }
}
