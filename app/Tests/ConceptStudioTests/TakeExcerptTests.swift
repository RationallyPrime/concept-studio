import AppKit
import AVFoundation
import ConceptCore
@testable import ConceptStudio
import Foundation
import PrevisCore
@testable import ShotsMedia
import Testing

/// Stills, movement and sound saved from one take. Every frame has its own grey, and every frame's sound its own level,
/// so a range that is off by one shows.
@MainActor @Suite("Save from a take")
struct TakeExcerptTests {
    private static let frames = 48
    private static let rate = 48000.0
    private static let samplesPerFrame = 2000
    private let root = temporaryTestDirectory("take-excerpt")
    private var scratch: URL {
        root.appendingPathComponent("scratch")
    }

    private func clean() {
        try? FileManager.default.removeItem(at: root)
    }

    /// A finished take. `soundFrames` shorter than the picture is what LTX delivers.
    private func take(soundFrames: Int? = frames) async throws -> (ProductionProject, SceneID, TakeRecord) {
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Kitchen")
        let shotID = scene.shots[0].id, id = UUID()
        let folder = try project.takeFolder(sceneID: scene.id, shotID: shotID, id: id).appendingPathComponent("outputs")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let movie = folder.appendingPathComponent("take.mov")
        try await Self.write(to: movie, soundFrames: soundFrames)
        let request = TakeRequest(recipeID: .clip, seed: 1, expectedFrameCount: Self.frames, graph: [:])
        var take = TakeRecord(takeID: id, shotID: shotID, sceneRevision: 1, request: request, inputs: [])
        take.outputs = try await [TakeOutput(
            server: .init(filename: "take.mov", subfolder: "", type: "output"), role: .playable,
            relativePath: ComputeJobRequest.relative(movie, within: root), format: "mov",
            byteCount: Data(contentsOf: movie).count, digest: RunArtifacts.sha256(of: movie),
            downloadedAt: Date(), media: .measure(movie)
        )]
        take.execution.state = .done
        try project.saveTake(take, sceneID: scene.id)
        return (project, scene.id, take)
    }

    private static func write(to movie: URL, soundFrames: Int?) async throws {
        let picture = movie.deletingLastPathComponent().appendingPathComponent("picture.mp4")
        defer { try? FileManager.default.removeItem(at: picture) }
        try await VideoWriter.write(
            to: picture, size: PixelSize(width: 128, height: 128), frameCount: frames
        ) { buffer, index in
            CVPixelBufferLockBaseAddress(buffer, [])
            defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
            let base = try #require(CVPixelBufferGetBaseAddress(buffer))
            memset(base, Int32(20 + index * 4), CVPixelBufferGetBytesPerRow(buffer) * 128)
        }
        let composition = AVMutableComposition()
        func add(_ url: URL, _ type: AVMediaType) async throws {
            let asset = AVURLAsset(url: url)
            let source = try await #require(asset.loadTracks(withMediaType: type).first)
            let track = try #require(composition.addMutableTrack(withMediaType: type, preferredTrackID: 0))
            let range = try await source.load(.timeRange)
            try withExtendedLifetime(asset) { try track.insertTimeRange(range, of: source, at: .zero) }
        }
        try await add(picture, .video)
        let sound = movie.deletingLastPathComponent().appendingPathComponent("sound.wav")
        defer { try? FileManager.default.removeItem(at: sound) }
        if let soundFrames {
            try writeSteps(soundFrames, to: sound)
            try await add(sound, .audio)
        }
        let export = try #require(AVAssetExportSession(
            asset: composition, presetName: AVAssetExportPresetPassthrough
        ))
        try await export.export(to: movie, as: .mov)
    }

    private static func writeSteps(_ frames: Int, to file: URL) throws {
        let format = try #require(AVAudioFormat(
            commonFormat: .pcmFormatInt16, sampleRate: rate, channels: 1, interleaved: true
        ))
        let count = frames * samplesPerFrame
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)))
        buffer.frameLength = AVAudioFrameCount(count)
        let samples = try #require(buffer.int16ChannelData)[0]
        for index in 0 ..< count {
            samples[index] = Int16((index / samplesPerFrame + 1) * 100)
        }
        try AVAudioFile(forWriting: file, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            .write(from: buffer)
    }

    private static func grey(_ image: CGImage) throws -> Int {
        let bytes = try #require(image.dataProvider?.data as Data?)
        return Int(bytes[image.bytesPerRow * 64 + 64 * image.bitsPerPixel / 8 + 1])
    }

    @Test func timedGuideFreezesAndReplaysTheApprovedPartOfTheKitchenTake() async throws {
        defer { clean() }
        var (project, sceneID, take) = try await take()
        var scene = try project.createScene(named: "The same kitchen")
        scene.shots[0].resize(frames: 209)
        let shot = scene.shots[0]
        let (video, movement) = try await project.extract(
            .movement, from: take, sceneID: sceneID, frames: 4 ... 25, into: scratch
        )
        let (audio, sound) = try await project.extract(
            .sound, from: take, sceneID: sceneID, frames: 4 ... 25, into: scratch
        )
        let picture = try project.saveExcerpt(video, movement, name: "Stir", role: .motion)
        let noise = try project.saveExcerpt(audio, sound, name: "Spoon", role: .audio)
        #expect(throws: StudioError.self) {
            try project.timedGuide(shot: shot, start: 188, visual: picture.id, sound: nil)
        }
        #expect(throws: StudioError.self) { try ShotAnchor.check(start: 96, length: 23, motion: true, in: shot) }
        for (visual, audible) in [(true, false), (false, true), (true, true)] {
            var plan = ShotPlan(writtenShot: "The spoon strikes the cup.", fixedSeed: 78)
            plan.timedGuide = try project.timedGuide(
                shot: shot, start: 96, visual: visual ? picture.id : nil, sound: audible ? noise.id : nil
            )
            let boundary = try project.timedGuide(
                shot: shot, start: 187, visual: visual ? picture.id : nil, sound: audible ? noise.id : nil
            )
            try boundary.check(in: shot, plan: plan)
            var keyed = plan
            keyed.setSource(.blockout, for: .last)
            if visual {
                #expect(throws: StudioError.self) { try boundary.check(in: shot, plan: keyed) }
            } else {
                try boundary.check(in: shot, plan: keyed)
            }
            let frozen = try await project.freezeTake(
                scene: scene, shot: shot, plan: plan, catalog: .bundled()
            ) { _ in throw CancellationError() }
            #expect(frozen.request.expectedFrameCount == 209)
            #expect(frozen.inputs.map(\.digest) == [
                visual ? picture.clip?.sha256 : nil,
                audible ? noise.clip?.sha256 : nil,
            ].compactMap { $0 })
            let copy = try project.replay(frozen)
            #expect(copy.inputs == frozen.inputs)
            try checkGuideSubmission(copy, export: visual && audible)
            try checkAnchorSupport(copy)
            let graph = H3CockpitGraph.Draft(copy.request.graph)
            #expect(graph.input("71", "anchor_frame") == .int(96))
            #expect(graph.input("71", "anchor_frames") == .int(22))
            #expect((graph.input("71", "anchor_images") != nil) == visual)
            #expect((graph.input("71", "anchor_audio") != nil) == audible)
        }
    }

    private func checkGuideSubmission(_ original: TakeRecord, export: Bool = false) throws {
        var take = original
        let route = try take.serverlessVariant
        #expect(route == .fl2va)
        take.request.graph = try take.request.draft(forGPU: "NVIDIA RTX PRO 6000 Blackwell Server Edition").nodes
        let input = try take.prepareHubTake(files: [:], directory: root)
        let assets = try #require(input["assets"]?.objectValue)
        #expect(assets.keys.count == original.inputs.count)
        for item in original.inputs {
            let socket = try #require(item.socket)
            let name = try #require(H3CockpitGraph.Draft(take.request.graph).value(socket)?.stringValue)
            let asset = try #require(assets[name]?.objectValue)
            #expect(asset["sha256"] == .string(item.digest))
            let retained = try Data(contentsOf: root.appendingPathComponent(item.retainedPath))
            #expect(asset["data"] == .string(retained.base64EncodedString()))
        }
        let queue = RunPodServerless(key: "fixture", transport: RunPodWire([:]), render: route)
        let body = try JSONValue.object(queue.submission(input)).pythonDumpsData()
        let file = root.appendingPathComponent("guide.json")
        try body.write(to: file)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        process.currentDirectoryURL = repo.appendingPathComponent("pod/scripts")
        process.arguments = ["python3", "-c", """
        import json, sys, tempfile
        from pathlib import Path
        import render_serverless as worker
        template = Path('../../app/Sources/ConceptStudio/Resources/Cockpit/fixed-graph.json')
        payload = json.loads(Path(sys.argv[1]).read_bytes())['input']
        worker.check_graph(payload['graph'], json.loads(template.read_text()))
        with tempfile.TemporaryDirectory() as folder:
            worker.stage_inputs(payload['graph'], payload['assets'], Path(folder))
        """, file.path]
        try process.run()
        process.waitUntilExit()
        try #require(process.terminationStatus == 0)
        if export, let path = ProcessInfo.processInfo.environment["CONCEPTSTUDIO_TIMED_GUIDE_OUTPUT"] {
            try body.write(to: URL(fileURLWithPath: path), options: .atomic)
        }
    }

    @Test func timedStillReachesTheServerlessWorkerAtItsApprovedFrame() async throws {
        defer { clean() }
        var (project, sceneID, take) = try await take()
        let scene = try project.createScene(named: "The same kitchen")
        let shot = scene.shots[0]
        let (file, excerpt) = try await project.extract(
            .still, from: take, sceneID: sceneID, frames: 9 ... 9, into: scratch
        )
        let asset = try project.saveExcerpt(file, excerpt, name: "Spoon", role: .character)
        var plan = ShotPlan(writtenShot: "The spoon strikes the cup.", fixedSeed: 78)
        let picture = try #require(asset.pictures.first)
        plan.timedGuide = try project.timedGuide(shot: shot, start: 18, visual: picture.id, sound: nil)
        let frozen = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled()
        ) { _ in throw CancellationError() }
        let graph = H3CockpitGraph.Draft(frozen.request.graph)
        #expect(graph.input("71", "anchor_frame") == .int(18))
        #expect(graph.input("71", "anchor_frames") == .int(1))
        try checkGuideSubmission(frozen)
    }

    @Test func timedTIFFRetainsAPNGAndLeavesTheOriginalUntouched() async throws {
        defer { clean() }
        var project = try ProductionProject.create(at: root)
        let scene = try project.createScene(named: "Kitchen")
        let shot = scene.shots[0]
        let file = root.appendingPathComponent("cup.tiff")
        let image = try ViewportLookThroughTests().makeSolidImage(width: 128, height: 96, red: 120)
        let original = try #require(NSBitmapImageRep(cgImage: image).tiffRepresentation)
        try original.write(to: file)
        let asset = project.newAsset(name: "Cup", role: .character)
        try project.storeAsset(asset)
        try project.addPictures([file], cuts: [:], originals: [file], to: asset.id)
        let picture = try #require(project.assets.first?.pictures.first)
        let guide = try project.timedGuide(shot: shot, start: 18, visual: picture.id, sound: nil)
        let input = try #require(guide.inputs.first)
        #expect(input.sourceID == picture.id.uuidString && input.retainedPath.hasSuffix(".png"))
        let retained = try Data(contentsOf: root.appendingPathComponent(input.retainedPath))
        #expect(retained.starts(with: [137, 80, 78, 71, 13, 10, 26, 10]))
        let decoded = try MediaEditor.orientedImage(retained)
        #expect(decoded.width == image.width && decoded.height == image.height)
        #expect(try Data(contentsOf: picture.source(in: root)) == original)
        var plan = ShotPlan(writtenShot: "A cup rocks.", fixedSeed: 78)
        plan.timedGuide = guide
        let frozen = try await project.freezeTake(
            scene: scene, shot: shot, plan: plan, catalog: .bundled()
        ) { _ in throw CancellationError() }
        try checkGuideSubmission(frozen)
    }

    private func checkAnchorSupport(_ take: TakeRecord) throws {
        var info = JSONObject()
        for (id, entry) in take.request.graph.pairs where id == "71" || id.hasPrefix("anchor-") {
            let node = try #require(entry.objectValue)
            let kind = try #require(node["class_type"]?.stringValue)
            var fields = JSONObject()
            for key in try #require(node["inputs"]?.objectValue).keys {
                fields[key] = .array([.string("STRING")])
            }
            info[kind] = .object(["input": .object(["optional": .object(fields)])])
        }
        try ProductionGraphCapabilities.validate(take, info: info)
        info["MMH3GenerateTakes"] = .object(["input": .object([:])])
        #expect(throws: StudioError.self) { try ProductionGraphCapabilities.validate(take, info: info) }
    }

    @Test func aStillMovementAndSoundKeepTheExactFramesAndReopenAsSeparateAssets() async throws {
        defer { clean() }
        var (project, sceneID, take) = try await take()
        let movie = try #require(take.completedMovie)
        let movieURL = root.appendingPathComponent(movie.relativePath)
        let range = 10 ... 33
        let wanted: [(kind: TakeExcerpt.Kind, name: String, role: ReferenceAssetRole)] = [
            (.still, "Ada at the stove", .character), (.movement, "Stirring", .motion), (.sound, "Spoon", .audio),
        ]
        for (kind, name, role) in wanted {
            let frames = kind == .still ? 20 ... 20 : range
            let (file, excerpt) = try await project.extract(
                kind, from: take, sceneID: sceneID, frames: frames, into: scratch
            )
            try project.saveExcerpt(file, excerpt, name: name, role: role, description: "From the kitchen.")
            // Saving the same part again points at the asset that has it.
            let again = try #require(throws: StudioError.self) {
                try project.saveExcerpt(file, excerpt, name: "Copy", role: role)
            }
            #expect(again.localizedDescription.contains(name))
        }
        try FileManager.default.removeItem(at: scratch)

        let reopened = try ProductionProject.open(at: root)
        #expect(reopened.assets.map(\.name) == wanted.map(\.name) && Set(reopened.assets.map(\.slug)).count == 3)
        #expect(reopened.assets.allSatisfy { $0.description == "From the kitchen." })
        let picture = try #require(reopened.assets[0].pictures.first)
        #expect(picture.excerpt?.takeID == take.id && picture.excerpt?.movieSHA256 == movie.digest)
        #expect(picture.excerpt?.firstFrame == 20 && picture.excerpt?.lastFrame == 20)
        let still = try MediaEditor.orientedImage(Data(contentsOf: picture.source(in: root)))
        let timeline = try await MediaEditor.videoTimeline(url: movieURL)
        func source(_ frame: Int) async throws -> Int {
            try await Self.grey(MediaEditor.frame(url: movieURL, at: timeline.times[frame], pixels: 0).image)
        }
        #expect(try await Self.grey(still) == source(20))

        // Movement: the same 24 pictures and no sound track at all.
        let movement = try #require(reopened.assets[1].clip)
        let clip = try movement.buildInput(in: root)
        #expect(clip.kind == .video)
        #expect(try await AVURLAsset(url: clip.fileURL).loadTracks(withMediaType: .audio).isEmpty)
        let cut = try await MediaEditor.videoTimeline(url: clip.fileURL)
        #expect(cut.times.count == range.count)
        for (index, frame) in [(0, 10), (23, 33)] {
            let shown = try await Self.grey(MediaEditor.frame(url: clip.fileURL, at: cut.times[index], pixels: 0).image)
            #expect(try await abs(shown - source(frame)) <= 1)
        }

        // Sound: the samples under those frames, from the first to the last.
        let sound = try #require(reopened.assets[2].clip).buildInput(in: root)
        #expect(sound.kind == .audio)
        let file = try AVAudioFile(forReading: sound.fileURL, commonFormat: .pcmFormatInt16, interleaved: true)
        #expect(file.length == Int64(range.count * Self.samplesPerFrame))
        var samples: [Int16] = []
        while file.framePosition < file.length {
            let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: 8192))
            try file.read(into: buffer)
            let read = try #require(buffer.int16ChannelData)[0]
            samples += UnsafeBufferPointer(start: read, count: Int(buffer.frameLength))
        }
        #expect(samples[0] == 1100 && samples[Self.samplesPerFrame] == 1200)
        #expect(samples.last == 3400)
    }

    @Test func missingSoundARangeOutsideTheTakeAndAChangedMovieSaveNothing() async throws {
        defer { clean() }
        var (project, sceneID, take) = try await take(soundFrames: nil)
        func refuses(_ kind: TakeExcerpt.Kind, _ frames: ClosedRange<Int>) async {
            await #expect(throws: StudioError.self) {
                _ = try await project.extract(kind, from: take, sceneID: sceneID, frames: frames, into: scratch)
            }
        }
        await refuses(.sound, 0 ... 10)
        await refuses(.movement, 40 ... 48)
        let (file, excerpt) = try await project.extract(
            .movement, from: take, sceneID: sceneID, frames: 0 ... 10, into: scratch
        )
        let saved = try project.saveExcerpt(file, excerpt, name: "Stirring", role: .motion)

        let movie = try root.appendingPathComponent(#require(take.completedMovie).relativePath)
        try Data("another movie".utf8).write(to: movie)
        await refuses(.still, 0 ... 0)
        #expect(try ProductionProject.open(at: root).assets.count == 1)

        // A saved clip that changed on disk is not handed to a build either.
        let clip = try #require(saved.clip)
        try Data("another clip".utf8).write(to: clip.source(in: root))
        #expect(throws: StudioError.self) { try clip.buildInput(in: root) }
        // Saving the same part again is the remedy the message gives. It mends that asset.
        let mended = try project.saveExcerpt(file, excerpt, name: "Copy", role: .motion)
        #expect(mended.id == saved.id && mended.name == "Stirring" && project.assets.count == 1)
        _ = try #require(mended.clip).buildInput(in: root)
    }

    /// LTX sound can stop about a frame before its picture. A real gap is refused.
    @Test func soundThatEndsJustBeforeThePictureIsKeptAndALongGapIsRefused() async throws {
        defer { clean() }
        let (project, sceneID, take) = try await take(soundFrames: Self.frames - 1)
        let (file, _) = try await project.extract(
            .sound, from: take, sceneID: sceneID, frames: 24 ... 47, into: scratch
        )
        #expect(try AVAudioFile(forReading: file).length == Int64(23 * Self.samplesPerFrame))
        await #expect(throws: StudioError.self) {
            _ = try await project.extract(.sound, from: take, sceneID: sceneID, frames: 47 ... 47, into: scratch)
        }
    }

    @Test func copyingTheAssetToAnotherProjectBringsItsClip() async throws {
        defer { clean() }
        var (project, sceneID, take) = try await take()
        let (file, excerpt) = try await project.extract(
            .movement, from: take, sceneID: sceneID, frames: 0 ... 10, into: scratch
        )
        let saved = try project.saveExcerpt(file, excerpt, name: "Stirring", role: .motion)
        let other = temporaryTestDirectory("take-excerpt-copy")
        defer { try? FileManager.default.removeItem(at: other) }
        var target = try ProductionProject.create(at: other)
        try target.copyAsset(saved, from: root, build: nil)
        clean()
        let copied = try #require(ProductionProject.open(at: other).assets.first?.clip)
        #expect(copied.excerpt == excerpt)
        #expect(try RunArtifacts.sha256(of: copied.buildInput(in: other).fileURL) == saved.clip?.sha256)
    }
}
