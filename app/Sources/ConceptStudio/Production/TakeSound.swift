import AVFoundation
import ConceptCore
import PrevisCore
import ShotsMedia
import SwiftUI
import UniformTypeIdentifiers

struct TakeSound: Identifiable {
    let id = UUID()
    let label: String
    let source: URL
    var frame: Int
    var gain: Float = 0.8
    var approvedDigest: String?

    /// A brief impact, with two damped ceramic resonances and a much lower table knock.
    static func cup(at url: URL) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24000),
              let samples = buffer.floatChannelData?[0] else { throw StudioError.message("Cannot create a cup sound.") }
        buffer.frameLength = buffer.frameCapacity
        for i in 0 ..< Int(buffer.frameLength) {
            let t = Double(i) / 48000
            let phase = t * 2 * Double.pi
            let body = sin(phase * 183) * exp(-65 * t)
            let ring = sin(phase * 2141) * exp(-19 * t) + 0.6 * sin(phase * 3217) * exp(-28 * t)
            samples[i] = Float(0.42 * body + 0.25 * ring)
        }
        try AVAudioFile(forWriting: url, settings: format.settings).write(from: buffer)
    }
}

@MainActor
extension ProductionProject {
    func addSound(
        to original: TakeRecord, sceneID: String, sounds: [TakeSound]
    ) async throws -> TakeRecord {
        try requireWritableScene(sceneID)
        let parent = try take(sceneID: sceneID, shotID: original.shotID, id: original.id)
        guard let output = parent.completedMovie, output.digest == original.completedMovie?.digest,
              let media = output.media, parent.canMixSound,
              !sounds.isEmpty
        else { throw StudioError.message("Choose a delivered 24 fps take and at least one sound.") }
        let movie = try reviewMovieURL(output, sceneID: sceneID, shotID: parent.shotID, takeID: parent.id)
        var inputs = [TakeInput(
            role: "source", slot: "Parent movie", sourceID: parent.id.uuidString,
            digest: output.digest, retainedPath: output.relativePath
        )]
        var layers: [(url: URL, frame: Int, gain: Float)] = []
        if media.audioTracks == 1 { layers.append((movie, 0, 1)) }
        for sound in sounds {
            try Task.checkCancellation()
            let access = sound.source.startAccessingSecurityScopedResource()
            defer { if access { sound.source.stopAccessingSecurityScopedResource() } }
            let input = try retainTakeInput(
                sound.source, role: "sound", slot: sound.label, sourceID: String(sound.frame), socket: nil
            )
            guard sound.approvedDigest == nil || sound.approvedDigest == input.digest else {
                throw StudioError.message("The approved voice recording changed.")
            }
            inputs.append(input)
            inputs[inputs.count - 1].strength = Double(sound.gain)
            layers.append((directory.appendingPathComponent(input.retainedPath), sound.frame, sound.gain))
        }
        let work = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: work) }
        let file = work.appendingPathComponent("movie.mp4")
        try await ScratchAudioMix.attach(sounds: layers, frames: media.frameCount, to: movie, output: file)
        let made = try await TakeMedia.measure(file)
        guard made.audioTracks == 1, made.covers(request: parent.request),
              made.width == media.width, made.height == media.height,
              try await Self.digest(movie) == output.digest else {
            throw StudioError.message("The take changed during the mix. No new take was saved.")
        }
        var child = TakeRecord(
            takeID: UUID(), shotID: parent.shotID, sceneRevision: parent.sceneRevision,
            request: parent.request, inputs: inputs
        )
        child.origin = "sound"
        child.setup = parent.setup
        if var opening = parent.inputs.first(where: { $0.slot == ShotFrameEndpoint.first.branch.rawValue }) {
            opening.socket = nil
            opening.stagedName = nil
            child.inputs.append(opening)
        }
        child.parentTakeID = parent.id
        child.appearances = parent.appearances
        child.cues = parent.cues
        child.runName = "Sound mix"
        child.cost.gpuCost = 0
        child.cost.basis = "Mixed on this Mac."
        child.execution.state = .done
        child.execution.deliveredAt = Date()
        let path = try takeFolder(sceneID: sceneID, shotID: parent.shotID, id: child.id)
            .appendingPathComponent("outputs/movie.mp4")
        child.outputs = try await [TakeOutput(
            server: .init(filename: "movie.mp4", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(path, within: directory), format: "mp4",
            byteCount: file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0, digest: Self.digest(file),
            downloadedAt: Date(), media: made
        )]
        try Task.checkCancellation()
        try requireWritableScene(sceneID)
        _ = try publishNewTake(child, sceneID: sceneID, movie: file)
        return child
    }
}

extension TakeRecord {
    /// The mixer lays sounds on the 24 fps grid of a movie that starts at zero, over at most one soundtrack.
    var canMixSound: Bool {
        guard let media = completedMovie?.media else { return false }
        return media.audioTracks <= 1 && TakeRepair.onShotGrid(media) && media.covers(request: request)
    }
}

struct TakeSoundButton: View {
    let project: ProductionProject
    let sceneID: String
    let shot: Shot
    let take: TakeRecord
    let frame: Int
    let saved: (TakeRecord) -> Void
    @State private var showing = false
    @State private var sounds = [TakeSound]()
    @State private var working = false
    @State private var problem = ""
    @State private var cup = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).wav")

    var body: some View {
        Button("Add sound…") {
            sounds = []
            problem = ""
            showing = true
        }
        .disabled(!take.canMixSound)
        .help(take.canMixSound ? "Mix a voice, effects or a score into a copy of this take."
            : "Sound can be added to a complete 24 fps take with no more than one soundtrack.")
        .sheet(isPresented: $showing) {
            editor.interactiveDismissDisabled(working).onDisappear { try? FileManager.default.removeItem(at: cup) }
        }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Sound for this take").font(.title2)
            if take.completedMovie?.media?.audioTracks == 1 { Text("The current soundtrack stays in the mix.") }
            Text("Starts at the playhead. Adjust the first frame and level of each sound. "
                + "Sounds stop at the cut. The picture and the original take stay intact.")
            HStack {
                Menu("Add sound") {
                    ForEach(project.assets) { asset in
                        if let voice = asset.voiceCasting?.approvedRecording {
                            Button("Approved voice · " + asset.name) {
                                do {
                                    let url = try voice.verifiedSource(in: project.directory)
                                    sounds.append(TakeSound(
                                        label: asset.name, source: url, frame: frame, approvedDigest: voice.sha256
                                    ))
                                } catch { problem = error.localizedDescription }
                            }
                        }
                    }
                    if !shot.audioClips.isEmpty {
                        Button("Timed recordings from Blockout") {
                            let folder = ScratchAudio.folder(beside: project.shotsURL(for: sceneID))
                            for clip in shot.audioClips where clip.recording.isValid {
                                sounds.append(TakeSound(
                                    label: "Blockout", source: folder.appendingPathComponent(clip.recording.fileName),
                                    frame: clip.startFrame
                                ))
                            }
                        }
                    }
                    Button("Voice, effects or score from file…") {
                        let panel = NSOpenPanel()
                        panel.allowedContentTypes = [.audio]
                        if panel.runModal() == .OK, let url = panel.url {
                            sounds.append(TakeSound(label: url.lastPathComponent, source: url, frame: frame))
                        }
                    }
                    Button("Cup on a table") {
                        do {
                            try TakeSound.cup(at: cup)
                            sounds.append(TakeSound(label: "Cup", source: cup, frame: frame, gain: 0.4))
                        } catch { problem = error.localizedDescription }
                    }
                }.fixedSize()
            }
            List($sounds) { $sound in
                HStack {
                    Text(sound.label).lineLimit(1).frame(width: 145, alignment: .leading)
                    Stepper(
                        "Frame \(sound.frame)",
                        value: $sound.frame,
                        in: 0 ... (take.request.expectedFrameCount - 1)
                    )
                    Slider(value: $sound.gain, in: 0 ... 1).accessibilityLabel("Level")
                    Button("Remove") { sounds.removeAll { $0.id == sound.id } }
                }
            }
            if !problem.isEmpty { Text(problem).foregroundStyle(.red) }
            HStack {
                Spacer()
                Button("Cancel") { showing = false }.keyboardShortcut(.cancelAction)
                Button("Save as new take") {
                    working = true
                    Task {
                        defer { working = false }
                        do {
                            let child = try await project.addSound(to: take, sceneID: sceneID, sounds: sounds)
                            showing = false
                            saved(child)
                        } catch { problem = error.localizedDescription }
                    }
                }.disabled(sounds.isEmpty).keyboardShortcut(.defaultAction)
            }
        }.padding(20).frame(width: 580, height: 380).disabled(working)
    }
}
