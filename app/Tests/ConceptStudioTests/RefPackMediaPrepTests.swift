import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import CoreVideo
import Foundation
import ShotsMedia
import Testing

@Suite("Shared RefPack media prep, white-cut roles, audio trim, and picture management")
struct RefPackMediaPrepTests {
    @Test func whiteCutRuleCoversAllSubjectAndOutfitRolesOnly() {
        for role in [RefPackRole.character, .subject, .outfit, .item] {
            #expect(role.supportsWhiteCut, "\(role) should support cutting onto white")
        }
        for role in [RefPackRole.location, .style, .video, .motion, .audio, .reference] {
            #expect(!role.supportsWhiteCut, "\(role) should not cut onto white")
        }
    }

    @Test func visualPrepAuditWarnsWithoutBlockingForCharacterOutfitAndLocation() {
        let front = URL(fileURLWithPath: "/tmp/front.png")
        let front2 = URL(fileURLWithPath: "/tmp/front2.png")
        let front3 = URL(fileURLWithPath: "/tmp/front3.png")
        let group = URL(fileURLWithPath: "/tmp/group.png")
        let threeQuarter = URL(fileURLWithPath: "/tmp/tq.png")
        let profile = URL(fileURLWithPath: "/tmp/profile.png")

        let sheetAudit = RefPackVisualPrepAudit.inspect(
            [front, front2, front3, group], role: .character,
            inspectFace: { url in
                url == group
                    ? FaceInspection(faceCount: 2, angle: .unknown)
                    : FaceInspection(faceCount: 1, angle: .front)
            }
        )
        #expect(sheetAudit.warnings.isEmpty)
        #expect(sheetAudit.inspectedCount == 4)
        #expect(sheetAudit.angleSpread.total == 3)
        let expressions = RefPackVisualPrepAudit.inspect(
            [group, front], role: .character,
            inspectFace: { _ in FaceInspection(faceCount: 4, angle: .unknown) }
        )
        #expect(expressions.warnings.isEmpty)
        #expect(expressions.angleSpread.total == 0)

        let flatAngles = RefPackVisualPrepAudit.inspect(
            [front, front2, front3, profile], role: .character,
            inspectFace: { _ in FaceInspection(faceCount: 1, angle: .front) }
        )
        #expect(flatAngles.warnings.contains { $0.contains("3/4 and profile") })

        let balanced = RefPackVisualPrepAudit.inspect(
            [front, front2, threeQuarter, profile], role: .character,
            inspectFace: { url in
                switch url {
                case threeQuarter: FaceInspection(faceCount: 1, angle: .threeQuarter)
                case profile: FaceInspection(faceCount: 1, angle: .profile)
                default: FaceInspection(faceCount: 1, angle: .front)
                }
            }
        )
        #expect(balanced.warnings.isEmpty)
        #expect(balanced.angleSpread.front == 2 && balanced.angleSpread.threeQuarter == 1
            && balanced.angleSpread.profile == 1)

        let mannequinOutfit = RefPackVisualPrepAudit.inspect(
            [URL(fileURLWithPath: "/tmp/flatlay.png")], role: .outfit, detectPerson: { _ in false }
        )
        #expect(mannequinOutfit.warnings.count == 1)
        #expect(mannequinOutfit.warnings[0].contains("No wearer detected"))

        let wornOutfit = RefPackVisualPrepAudit.inspect(
            [URL(fileURLWithPath: "/tmp/worn.png")], role: .outfit, detectPerson: { _ in true }
        )
        #expect(wornOutfit.warnings.isEmpty)

        let busyLocation = RefPackVisualPrepAudit.inspect(
            [URL(fileURLWithPath: "/tmp/hall.png")], role: .location, detectPerson: { _ in true }
        )
        #expect(busyLocation.warnings.count == 1)
        #expect(busyLocation.warnings[0].contains("hall.png"))

        let emptyLocation = RefPackVisualPrepAudit.inspect(
            [URL(fileURLWithPath: "/tmp/empty.png")], role: .location, detectPerson: { _ in false }
        )
        #expect(emptyLocation.warnings.isEmpty)
    }

    @Test func audioTrimmerRemovesLeadingSilenceWhileKeepingSampleRateAndTone() throws {
        let dir = temporaryTestDirectory("refpack-audio-trim")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("voice.wav")
        try writeWAV(to: source, sampleRate: 16000, leadingSilence: 1.0, toneSeconds: 0.8, amplitude: 1.25)

        let before = try AudioReferenceAudit.inspect(url: source)
        #expect(before.hasLeadingSilenceWarning && before.leadingSilenceSeconds >= 0.95)

        let destination = dir.appendingPathComponent("voice-trimmed.wav")
        let result = try RefPackAudioTrimmer.trimLeadingSilence(from: source, to: destination)
        #expect(result.outputURL == destination)
        #expect(result.trimmedSeconds >= 0.95 && result.trimmedSeconds <= 1.0)

        let after = try AudioReferenceAudit.inspect(url: destination)
        #expect(after.sampleRate == 16000)
        #expect(!after.hasLeadingSilenceWarning && after.leadingSilenceSeconds <= 0.05)
        #expect(after.durationSeconds >= 0.78 && after.durationSeconds <= 0.85)

        // Verify float32 source precision is preserved without 16-bit quantization or clipping.
        let originalSamples = try readMonoFloatSamples(from: source)
        let trimmedSamples = try readMonoFloatSamples(from: destination)
        let skipped = originalSamples.count - trimmedSamples.count
        #expect(skipped == Int((result.trimmedSeconds * 16000).rounded()))
        let peakAfter = trimmedSamples.map { abs($0) }.max() ?? 0
        #expect(peakAfter > 1.2)
        for index in 0 ..< trimmedSamples.count {
            #expect(abs(trimmedSamples[index] - originalSamples[skipped + index]) < 1e-6)
        }

        // Verify 16-bit integer PCM stays 16-bit integer PCM with exact sample preservation.
        let int16Source = dir.appendingPathComponent("voice16.wav")
        try writeWAV(to: int16Source, sampleRate: 16000, leadingSilence: 0.6, toneSeconds: 0.4, int16: true)
        let int16Dest = dir.appendingPathComponent("voice16-trimmed.wav")
        _ = try RefPackAudioTrimmer.trimLeadingSilence(from: int16Source, to: int16Dest)
        let int16File = try AVAudioFile(forReading: int16Dest)
        #expect((int16File.fileFormat.settings[AVLinearPCMBitDepthKey] as? Int) == 16)
        #expect((int16File.fileFormat.settings[AVLinearPCMIsFloatKey] as? Bool) == false)

        let silent = dir.appendingPathComponent("silent.wav")
        try writeWAV(to: silent, sampleRate: 16000, leadingSilence: 0.5, toneSeconds: 0)
        #expect(throws: Error.self) {
            _ = try RefPackAudioTrimmer.trimLeadingSilence(from: silent)
        }
    }

    @Test func productionAssetPictureManagementReordersReplacesCutsRevertsAndRemoves() throws {
        let root = temporaryTestDirectory("cast-picture-mgmt")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let outfit = project.newAsset(name: "Flight Leathers", role: .outfit)
        #expect(outfit.requiresCut)
        try project.storeAsset(outfit)

        let first = root.appendingPathComponent("front.png")
        let second = root.appendingPathComponent("back.png")
        let cut1 = root.appendingPathComponent("cut1.png")
        let cut2 = root.appendingPathComponent("cut2.png")
        try Data([1, 2]).write(to: first)
        try Data([3, 4]).write(to: second)
        try Data([10, 20]).write(to: cut1)
        try Data([30, 40]).write(to: cut2)
        try project.addPictures([first, second], cuts: [first: cut1], to: outfit.id)

        let added = try #require(project.assets.first).pictures
        #expect(added.count == 2)
        let p1 = added[0]
        let p2 = added[1]

        // Reorder: move second earlier.
        try project.movePicture(p2.id, offset: -1, in: outfit.id)
        #expect(try ProductionProject.open(at: root).assets.first?.pictures.map(\.id) == [p2.id, p1.id])

        // Replace cut on first picture and verify old cut file is removed while original stays intact.
        let oldCutURL = try p1.source(in: root)
        try project.replaceCut(cut2, for: p1.id, in: outfit.id)
        let updatedP1 = try #require(ProductionProject.open(at: root).assets.first?.pictures.first { $0.id == p1.id })
        #expect(try Data(contentsOf: updatedP1.source(in: root)) == Data([30, 40]))
        #expect(try Data(contentsOf: updatedP1.source(in: root, useCut: false)) == Data([1, 2]))
        #expect(!FileManager.default.fileExists(atPath: oldCutURL.path))

        // Revert to original clears approvedCut and deletes cut file.
        let replacedCutURL = try updatedP1.source(in: root)
        try project.replaceCut(nil, for: p1.id, in: outfit.id)
        let reverted = try #require(ProductionProject.open(at: root).assets.first?.pictures.first { $0.id == p1.id })
        #expect(reverted.approvedCut == nil)
        #expect(reverted.originalApproved == true)
        #expect(!FileManager.default.fileExists(atPath: replacedCutURL.path))
        #expect(try Data(contentsOf: reverted.source(in: root)) == Data([1, 2]))

        // Remove picture deletes stored files and updates manifest.
        let origP2 = try p2.source(in: root, useCut: false)
        try project.removePicture(p2.id, from: outfit.id)
        #expect(try ProductionProject.open(at: root).assets.first?.pictures.map(\.id) == [p1.id])
        #expect(!FileManager.default.fileExists(atPath: origP2.path))
    }

    @MainActor @Test func projectReferenceEditorShowsWhiteCutToggleForOutfitAndHidesItForLocation() async throws {
        let root = temporaryTestDirectory("editor-white-cut-roles")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        var production = try ProductionProject.create(at: root)
        let outfit = production.newAsset(name: "Rider Vest", role: .outfit)
        let hall = production.newAsset(name: "Great Hall", role: .location)
        try production.storeAsset(outfit)
        try production.storeAsset(hall)
        session.production = production

        let outfitControls = ShotControls(
            content: ProjectReferenceEditor(session: session, directory: root, productionAsset: outfit) {},
            size: CGSize(width: 650, height: 590)
        )
        defer { outfitControls.close() }
        try await outfitControls.requireText("Cut outfit pictures onto white on this Mac")

        let locationControls = ShotControls(
            content: ProjectReferenceEditor(session: session, directory: root, productionAsset: hall) {},
            size: CGSize(width: 650, height: 590)
        )
        defer { locationControls.close() }
        try await locationControls.requireText("Build RefPack")
        #expect(!locationControls.containsText("onto white on this Mac"))
    }

    @Test func productionAssetCropPicturePreservesNativePixelsClearsStaleCutAndSyncsRebuildRequest() throws {
        let root = temporaryTestDirectory("cast-crop-and-rebuild")
        defer { try? FileManager.default.removeItem(at: root) }
        var project = try ProductionProject.create(at: root)
        let character = project.newAsset(name: "Violet", role: .character)
        try project.storeAsset(character)

        let portrait = root.appendingPathComponent("portrait.png")
        let portrait2 = root.appendingPathComponent("portrait2.png")
        let oldCut = root.appendingPathComponent("old-cut.png")
        try makeSolidPNG(width: 100, height: 80).write(to: portrait)
        try makeSolidPNG(width: 64, height: 64).write(to: portrait2)
        try makeSolidPNG(width: 100, height: 80).write(to: oldCut)
        try project.addPictures([portrait, portrait2], cuts: [portrait: oldCut], to: character.id)

        let added = try #require(project.assets.first).pictures
        let first = added[0]
        let second = added[1]
        let prevOriginal = try first.source(in: root, useCut: false)
        let prevCut = try first.source(in: root)

        try project.cropPicture(first.id, to: CGRect(x: 0.2, y: 0.25, width: 0.5, height: 0.5), in: character.id)

        let reloadedAsset = try #require(ProductionProject.open(at: root).assets.first)
        let croppedPic = try #require(reloadedAsset.pictures.first { $0.id == first.id })
        #expect(croppedPic.name == first.name && croppedPic.approvedCut == nil)
        #expect(!FileManager.default.fileExists(atPath: prevOriginal.path))
        #expect(!FileManager.default.fileExists(atPath: prevCut.path))
        let croppedImage = try MediaEditor.orientedImage(Data(contentsOf: croppedPic.source(in: root)))
        #expect(croppedImage.width == 50 && croppedImage.height == 40)

        // Move second picture ahead of first and verify rebuiltRequest tracks live asset.pictures order.
        try project.movePicture(second.id, offset: -1, in: character.id)
        let reordered = try #require(ProductionProject.open(at: root).assets.first)
        let audio = ReferenceAssetBuildInput(
            sampleID: "voice.wav", fileURL: root.appendingPathComponent("voice.wav"), kind: .audio
        )
        let prior = ReferenceAssetBuildRequest(
            slug: reordered.slug,
            name: "Old Name",
            trigger: nil,
            config: ConceptReferenceConfig(
                role: .character, referenceDescription: "Stale text.", descriptionAuthoredByCaptioner: true,
                referenceMegapixels: 0.5, videoFramePolicy: .trimTail
            ),
            visualInputs: [ReferenceAssetBuildInput(sampleID: "stale.png", fileURL: portrait, kind: .image)],
            audioInput: audio
        )
        let rebuilt = reordered.rebuiltRequest(from: prior, description: "", in: root)
        #expect(rebuilt.name == "Violet")
        #expect(rebuilt.visualInputs.map(\.sampleID) == [second.name, first.name])
        #expect(rebuilt.audioInput == audio)
        #expect(rebuilt.config.referenceMegapixels == 0.5 && rebuilt.config.videoFramePolicy == .trimTail)
        #expect(rebuilt.config.referenceDescription.isEmpty && !rebuilt.config.descriptionAuthoredByCaptioner)
    }

    @Test func videoTrimmerTrimsRangeWithoutRescalingNativeDimensions() async throws {
        let dir = temporaryTestDirectory("refpack-video-trim")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("clip.mp4")
        try await writeTestMP4(to: source, width: 320, height: 240, fps: 15, frameCount: 30)

        let destination = dir.appendingPathComponent("clip-trimmed.mp4")
        let result = try await RefPackVideoTrimmer.trim(
            from: source, startSeconds: 0.5, endSeconds: 1.5, to: destination
        )
        #expect(result.outputURL == destination)
        #expect(result.width == 320 && result.height == 240)
        #expect(result.durationSeconds >= 0.85 && result.durationSeconds <= 1.15)

        await #expect(throws: Error.self) {
            _ = try await RefPackVideoTrimmer.trim(from: source, startSeconds: 0.5, endSeconds: 0.7)
        }
    }

    @MainActor @Test func serverlessUIAndEndpointControlsReflectServerlessState() async throws {
        let root = temporaryTestDirectory("serverless-ui-controls")
        defer { try? FileManager.default.removeItem(at: root) }
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.gpu.provider = RunPodProvider(key: "rp_test_key_for_ui", transport: OfflineTestTransport())
        #expect(session.gpu.canBuildReferenceServerless)
        #expect(session.gpu.refPackBuildActionTitle == "Build RefPack")
        let charges = try #require(session.gpu.refPackBuildSummary)
        #expect(charges.contains("RunPod Serverless") && charges.contains("startup"))
        #expect(charges.contains("idle time") && charges.contains("storage"))

        var production = try ProductionProject.create(at: root)
        let asset = production.newAsset(name: "Xaden", role: .character)
        try production.storeAsset(asset)
        session.production = production

        let editorControls = ShotControls(
            content: ProjectReferenceEditor(session: session, directory: root, productionAsset: asset) {},
            size: CGSize(width: 650, height: 590)
        )
        defer { editorControls.close() }
        try await editorControls.requireText(charges)

        let saved = RunPodServerless.Endpoint(
            endpointID: "ep_test_123", templateID: "tpl_test_456", image: "ghcr.io/test/refpack:v1"
        )
        let fingerprint = session.gpu.runpodKeyFingerprint
        try preferences.defaults.set(
            JSONEncoder().encode(saved),
            forKey: "ConceptStudio.refpackEndpoint.\(fingerprint)"
        )
        let endpointControls = ShotControls(
            content: RefPackServerlessEndpointSection(session: session) { _ in },
            size: CGSize(width: 480, height: 180)
        )
        defer { endpointControls.close() }
        try await endpointControls.requireText("ep_test_123")
        try await endpointControls.requireText("GPU charges stop when the endpoint scales down to zero workers.")
        try await endpointControls.requireText("Remove build endpoint")
    }

    private func writeWAV(
        to url: URL,
        sampleRate: Double,
        leadingSilence: Double,
        toneSeconds: Double,
        amplitude: Float = 0.5,
        int16: Bool = false
    ) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1))
        let silenceFrames = Int((leadingSilence * sampleRate).rounded())
        let toneFrames = Int((toneSeconds * sampleRate).rounded())
        let total = max(1, silenceFrames + toneFrames)
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)))
        buffer.frameLength = AVAudioFrameCount(total)
        let channel = try #require(buffer.floatChannelData)[0]
        for index in 0 ..< silenceFrames {
            channel[index] = 0
        }
        for index in 0 ..< toneFrames {
            channel[silenceFrames + index] = amplitude * sin(Float(index) * 2 * .pi * 440 / Float(sampleRate))
        }
        let settings: [String: Any] = if int16 {
            [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: 1,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false,
            ]
        } else {
            format.settings
        }
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    private func readMonoFloatSamples(from url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let chunkFrames: AVAudioFrameCount = 4096
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunkFrames))
        var samples: [Float] = []
        samples.reserveCapacity(Int(file.length))
        while file.framePosition < file.length {
            buffer.frameLength = 0
            try file.read(into: buffer, frameCount: chunkFrames)
            guard buffer.frameLength > 0 else { break }
            let ptr = try #require(buffer.floatChannelData)[0]
            samples.append(contentsOf: UnsafeBufferPointer(start: ptr, count: Int(buffer.frameLength)))
        }
        return samples
    }

    private func makeSolidPNG(width: Int, height: Int) throws -> Data {
        guard let context = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw StudioError.message("Could not allocate test bitmap.") }
        context.setFillColor(red: 0.25, green: 0.5, blue: 0.75, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = context.makeImage() else { throw StudioError.message("Could not render test image.") }
        return try MediaEditor.png(image)
    }

    private func writeTestMP4(to url: URL, width: Int, height: Int, fps: Int32, frameCount: Int) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        let settings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ]
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: settings)
        let attributes: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
        ]
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input, sourcePixelBufferAttributes: attributes
        )
        writer.add(input)
        writer.startWriting()
        writer.startSession(atSourceTime: .zero)
        for index in 0 ..< frameCount {
            while !input.isReadyForMoreMediaData {
                if writer.status == .failed { throw writer.error ?? StudioError.message("Synthetic encoder failed") }
                try await Task.sleep(for: .milliseconds(5))
            }
            var buffer: CVPixelBuffer?
            let status = CVPixelBufferCreate(
                kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer
            )
            #expect(status == kCVReturnSuccess)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, Int32((index * 7) % 255), CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(index), timescale: fps)
            #expect(adaptor.append(pixelBuffer, withPresentationTime: pts))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }
}

extension RefPackMediaPrepTests {
    @Test func originalIsAnExplicitDecisionAcrossImportReviewCopyAndCrop() throws {
        let root = temporaryTestDirectory("original-approval")
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try ProductionProject.create(at: root)
        let person = film.newAsset(name: "Amara", role: .character)
        try film.storeAsset(person)
        let urls = ["expressions", "front", "turnaround"].map { root.appendingPathComponent($0 + ".png") }
        for file in urls {
            try makeSolidPNG(width: 96, height: 64).write(to: file)
        }
        let cut = root.appendingPathComponent("white.png")
        try makeSolidPNG(width: 64, height: 64).write(to: cut)
        var review = ApprovedCharacterCuts(storage: CharacterCutFiles())
        review.decide(urls[0], cut: nil)
        review.decide(urls[1], cut: cut)
        try film.addPictures(urls, cuts: review.files, originals: review.originals, to: person.id)
        let before = try #require(ProductionProject.open(at: root).assets.first)
        #expect(before.picturesNeedingCut.map(\.name) == ["turnaround.png"])
        let original = try before.pictures[0].source(in: root)
        let unreviewed = try before.pictures[2].source(in: root)
        try film.approveCuts([:], originals: [unreviewed], for: person.id)
        let after = try #require(ProductionProject.open(at: root).assets.first)
        #expect(after.picturesNeedingCut.isEmpty)
        #expect(after.pictures[0].approvedCut == nil)
        let inputs = after.currentPictureBuildInputs(in: root)
        #expect(inputs[0].fileURL == original && inputs[0].originalURL == nil)
        #expect(inputs[1].originalURL != nil)
        let appearance = try film.addAppearance(named: "Cloak", copying: person.id)
        #expect(appearance.picturesNeedingCut.isEmpty)
        try film.cropPicture(after.pictures[0].id, to: CGRect(x: 0, y: 0, width: 0.5, height: 1), in: person.id)
        let cropped = try #require(ProductionProject.open(at: root).assets.first)
        #expect(cropped.picturesNeedingCut.map(\.id) == [after.pictures[0].id])
        try film.replaceCut(cut, for: after.pictures[2].id, in: person.id)
        #expect(film.assets.first?.pictures[2].originalApproved == nil)
    }

    @MainActor @Test func useOriginalButtonSurvivesReopeningAndSkipsTheNextBuildReview() async throws {
        let root = temporaryTestDirectory("original-button")
        defer { try? FileManager.default.removeItem(at: root) }
        var film = try ProductionProject.create(at: root)
        let person = film.newAsset(name: "Amara", role: .character)
        try film.storeAsset(person)
        let file = root.appendingPathComponent("expressions.png")
        try makeSolidPNG(width: 96, height: 64).write(to: file)
        try film.addPictures([file], cuts: [:], to: person.id)
        let picture = try #require(film.assets.first?.pictures.first)
        let input = try ReferenceAssetBuildInput(
            sampleID: picture.name,
            fileURL: picture.source(in: root),
            kind: .image
        )
        var decision: ApprovedCharacterCuts?
        let review = ShotControls(content: CharacterCutReview(inputs: [input]) { decision = $0 })
        defer { review.close() }
        try await review.press("Use original")
        let saved = try #require(decision)
        try film.approveCuts(saved.files, originals: saved.originals, for: person.id)
        let reopened = try ProductionProject.open(at: root)
        let asset = try #require(reopened.assets.first)
        #expect(asset.picturesNeedingCut.isEmpty)
        let preferences = IsolatedDefaults()
        defer { preferences.remove() }
        let session = StudioSession(
            preferences: preferences.defaults,
            secrets: MemorySecretStore(),
            computeURL: root.appendingPathComponent("compute.json")
        )
        session.production = reopened
        let editor = ShotControls(content: ProjectReferenceEditor(
            session: session,
            directory: root,
            productionAsset: asset
        ) {})
        defer { editor.close() }
        try await editor.requireText("Build RefPack")
        #expect(!editor.containsText("Cut character pictures onto white on this Mac"))
    }
}

private struct OfflineTestTransport: HTTPTransport {
    func send(_: URLRequest) async throws -> HTTPResponse {
        HTTPResponse(status: 500, body: Data())
    }
}
