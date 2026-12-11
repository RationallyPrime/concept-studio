import AVFoundation
@testable import ConceptStudio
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

        let groupAudit = RefPackVisualPrepAudit.inspect(
            [front, front2, front3, group], role: .character,
            inspectFace: { url in
                url == group
                    ? FaceInspection(faceCount: 2, angle: .unknown)
                    : FaceInspection(faceCount: 1, angle: .front)
            }
        )
        #expect(groupAudit.warnings.contains { $0.contains("group.png shows 2 faces") })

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
}
