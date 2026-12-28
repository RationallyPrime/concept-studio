import ConceptCore
import Foundation
import PrevisCore
import SwiftUI

extension TakeRecord {
    var hasTimedGuide: Bool {
        inputs.contains { $0.role == "anchor" }
    }
}

/// A retained Cast & World selection on the 24 fps shot clock. End frames stay separate.
struct ShotAnchor: Codable, Equatable {
    static let picture = H3CockpitFieldAddress(node: "anchor-still", input: "image")
    static let pictureExtensions: Set<String> = ["png", "jpeg", "jpg", "webp"]
    static let motion = H3CockpitFieldAddress(node: "anchor-motion", input: "file")
    static let sound = H3CockpitFieldAddress(node: "anchor-sound", input: "audio")

    let start: Int
    let length: Int
    let inputs: [TakeInput]

    var label: String {
        let span = length == 1 ? "Frame \(start)" : "Frames \(start)–\(start + length - 1)"
        return span + " · " + inputs.map(\.slot).joined(separator: " + ")
    }

    static func check(start: Int, length: Int, motion: Bool, in shot: Shot) throws {
        guard shot.model == .h3, start > 0, length > 0, start < shot.frameCount - 1,
              length <= shot.frameCount - start else {
            throw StudioError.message("Start after frame 0 and keep the whole guide inside this H3 shot.")
        }
        if motion, !FrameGrid.isValid(length) {
            let shorter = (1 ... length).last(where: FrameGrid.isValid)
            let hint = shorter.map { "In Take review save the first \($0) frames to omit \(length - $0)." }
                ?? "Save at least five frames or choose a still."
            throw StudioError.message("H3 cannot use all \(length) frames. " + hint + " Nothing was trimmed.")
        }
    }

    func check(in shot: Shot, plan: ShotPlan) throws {
        guard plan.recipe(for: shot) == .clip
        else { throw StudioError.message("A timed guide needs a single H3 clip window.") }
        try Self.check(start: start, length: length, motion: inputs.contains { $0.socket == Self.motion }, in: shot)
        if start + length == shot.frameCount, plan.source(for: .last) != .none,
           inputs.contains(where: { $0.socket != Self.sound }) {
            throw StudioError.message("Move the guide earlier or remove the last frame. They overlap.")
        }
    }

    static func checkPicture(_ input: TakeInput) throws {
        let ext = (input.retainedPath as NSString).pathExtension.lowercased()
        if input.socket == picture, !pictureExtensions.contains(ext) {
            throw StudioError.message("Choose the timed picture again in Staging to prepare it for rendering.")
        }
    }

    func verify(in project: ProductionProject, shot: Shot, plan: ShotPlan) throws {
        try check(in: shot, plan: plan)
        for input in inputs {
            try Self.checkPicture(input)
            guard let url = ReferenceAssetPaths.confinedURL(relativePath: input.retainedPath, in: project.directory),
                  try RunArtifacts.sha256(of: url) == input.digest else {
                throw StudioError.message("Choose \(input.slot) again in Staging. Its saved bytes changed.")
            }
        }
    }

    func connect(to nodes: JSONObject) throws -> JSONObject {
        var draft = H3CockpitGraph.Draft(nodes)
        draft.set("71", "anchor_frame", .int(start))
        draft.set("71", "anchor_frames", .int(length))
        for input in inputs {
            guard let socket = input.socket else { throw StudioError.message("Choose the timed guide again.") }
            let kind: String
            switch socket {
            case Self.picture: kind = "LoadImage"
            case Self.sound: kind = "LoadAudio"
            case Self.motion: kind = "LoadVideo"
            default: throw StudioError.message("The timed guide has an unknown source.")
            }
            draft.nodes[socket.node] = .object([
                "class_type": .string(kind),
                "inputs": .object([socket.input: .string(URL(fileURLWithPath: input.retainedPath).lastPathComponent)]),
            ])
            if socket == Self.motion {
                draft.nodes["anchor-frames"] = .object([
                    "class_type": .string("GetVideoComponents"), "inputs": .object([:]),
                ])
                draft.connect("anchor-frames", "video", from: socket.node)
                draft.connect("71", "anchor_images", from: "anchor-frames")
            } else {
                draft.connect("71", socket == Self.sound ? "anchor_audio" : "anchor_images", from: socket.node)
            }
        }
        return draft.nodes
    }
}

extension ProductionProject {
    func timedGuide(shot: Shot, start: Int, visual: UUID?, sound: UUID?) throws -> ShotAnchor {
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        var inputs: [TakeInput] = []
        var length: Int?
        for (id, audio) in [(visual, false), (sound, true)] {
            guard let id else { continue }
            let file: URL
            let slot: String
            let socket: H3CockpitFieldAddress
            let count: Int
            if let asset = assets.first(where: { $0.id == id }), let clip = asset.clip,
               clip.excerpt.kind == (audio ? .sound : .movement) {
                file = try clip.source(in: directory)
                slot = asset.name
                socket = audio ? ShotAnchor.sound : ShotAnchor.motion
                count = clip.excerpt.lastFrame - clip.excerpt.firstFrame + 1
                guard try RunArtifacts.sha256(of: file) == clip.sha256 else {
                    throw StudioError.message("Restore the approved clip for \(slot).")
                }
            } else if !audio, let still = assets.lazy.flatMap(\.pictures).first(where: { $0.id == id }) {
                let source = try still.source(in: directory)
                if ShotAnchor.pictureExtensions.contains(source.pathExtension.lowercased()) {
                    file = source
                } else {
                    file = temporary.appendingPathComponent("guide.png")
                    try AtomicFile.write(MediaEditor.orientedPNG(Data(contentsOf: source)), to: file)
                }
                slot = still.name
                socket = ShotAnchor.picture
                count = 1
            } else {
                throw StudioError.message("Choose a saved picture, movement or sound from Cast & World.")
            }
            try ShotAnchor.check(start: start, length: count, motion: socket == ShotAnchor.motion, in: shot)
            if let length, length != count {
                throw StudioError.message("Save matching spans for movement and sound. Nothing was trimmed.")
            }
            length = count
            try inputs.append(retainTakeInput(
                file, role: "anchor", slot: "Timed guide · " + slot, sourceID: id.uuidString, socket: socket
            ))
        }
        guard let length else { throw StudioError.message("Choose movement, a picture or sound.") }
        return ShotAnchor(start: start, length: length, inputs: inputs)
    }
}

struct ShotAnchorButton: View {
    let project: ProductionProject
    let shot: Shot
    @Binding var plan: ShotPlan
    @State private var choosing = false
    @State private var visual: UUID?
    @State private var audio: UUID?
    @State private var frame = 1
    @State private var problem: String?

    var body: some View {
        HStack {
            Button("Time a guide…") {
                let inputs = plan.timedGuide?.inputs ?? []
                visual = inputs.first { $0.socket != ShotAnchor.sound }?.sourceID.flatMap(UUID.init(uuidString:))
                audio = inputs.first { $0.socket == ShotAnchor.sound }?.sourceID.flatMap(UUID.init(uuidString:))
                frame = plan.timedGuide?.start ?? max(1, shot.frameCount / 2)
                problem = nil
                choosing = true
            }
            .disabled(shot.model != .h3 || plan.recipe(for: shot) != .clip)
            if let guide = plan.timedGuide {
                Text(guide.label).lineLimit(1)
                Button("Remove guide") { plan.timedGuide = nil }
            }
            if shot.model != .h3 || plan.recipe(for: shot) != .clip {
                Text("Timed guides apply to single-window H3 clips only.").foregroundStyle(.secondary)
            }
            Spacer()
        }
        .controlSize(.small)
        .sheet(isPresented: $choosing) { editor }
    }

    private var editor: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Time a guide").font(.title2)
            Text("Choose a still, movement or sound from Cast & World. Save a span in Take review first. "
                +
                "For movement, mark 5, 22, 39 or another 17 frames beyond that. Pair it with sound of the same length.")
            Picker("Picture", selection: $visual) {
                Text("None").tag(nil as UUID?)
                ForEach(project.assets) { asset in
                    if let clip = asset.clip, clip.excerpt.kind == .movement {
                        Text(asset.title + " · " + clip.excerpt.rangeLabel).tag(Optional(asset.id))
                    }
                    ForEach(asset.pictures, id: \.id) { still in
                        Text(asset.title + " · " + still.name).tag(Optional(still.id))
                    }
                }
            }
            Picker("Sound", selection: $audio) {
                Text("None").tag(nil as UUID?)
                ForEach(project.assets) { asset in
                    if let clip = asset.clip, clip.excerpt.kind == .sound {
                        Text(asset.title + " · " + clip.excerpt.rangeLabel).tag(Optional(asset.id))
                    }
                }
            }
            Stepper(
                "Start on frame \(frame) of 0–\(shot.frameCount - 1)",
                value: $frame,
                in: 1 ... max(1, shot.frameCount - 2)
            )
            if let problem { StudioNotice(problem, symbol: "exclamationmark.triangle") }
            HStack {
                Button("Cancel") { choosing = false }
                Spacer()
                Button("Use guide") {
                    do {
                        let guide = try project.timedGuide(shot: shot, start: frame, visual: visual, sound: audio)
                        try guide.check(in: shot, plan: plan)
                        plan.timedGuide = guide
                        choosing = false
                    } catch { problem = error.localizedDescription }
                }
                .disabled(visual == nil && audio == nil)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24).frame(width: 465)
    }
}
