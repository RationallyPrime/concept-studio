import AVFoundation
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import CoreVideo
import Foundation
import ImageIO
import ShotsMedia
import Testing
import UniformTypeIdentifiers

@Suite("Serverless RefPack phone media preparation", .serialized)
struct ServerlessReferenceMediaPrepTests {
    @Test func phoneHEICAndWhiteCutPNGShrinkWithOrientationParityAndPixelEquivalence() async throws {
        let dir = temporaryTestDirectory("serverless-phone-pictures")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 4:3 landscape phone HEIC (>1.5x RefPack target) tagged EXIF Orientation 6 -> upright portrait 1350 x 1800.
        let heicURL = dir.appendingPathComponent("IMG_0001.heic")
        try FileManager.default.copyItem(at: MediaFixtures.rotatedHEIC, to: heicURL)
        let original = try #require(CGImageSourceCreateWithURL(heicURL as CFURL, nil))
        let properties = try #require(CGImageSourceCopyPropertiesAtIndex(original, 0, nil) as? [CFString: Any])
        #expect(CGImageSourceGetType(original) as String? == UTType.heic.identifier)
        #expect(properties[kCGImagePropertyOrientation] as? Int == 6)
        #expect(properties[kCGImagePropertyPixelWidth] as? Int == 1800)
        #expect(properties[kCGImagePropertyPixelHeight] as? Int == 1350)
        // 12 MP white-cut PNG (large uncompressed cutout).
        let cutURL = dir.appendingPathComponent("violet-cut.png")
        try writeWhiteCutPNG(to: cutURL)

        let rawFiles = [
            StagedReferenceInput(source: heicURL, stagedName: "s0001.heic", sampleID: "IMG_0001.heic", isAudio: false),
            StagedReferenceInput(source: cutURL, stagedName: "s0002.png", sampleID: "violet-cut.png", isAudio: false),
        ]
        let manifest = makeManifest(
            role: .character,
            megapixels: 0.7,
            sources: [
                .init(filename: "s0001.heic", kind: .image, maskFilename: nil, originalName: "IMG_0001.heic"),
                .init(filename: "s0002.png", kind: .image, maskFilename: nil, originalName: "violet-cut.png"),
            ]
        )

        let prepared = try await ServerlessReferenceMediaPrep.prepare(files: rawFiles, manifest: manifest)
        defer { prepared.cleanup() }

        #expect(prepared.files.count == 2)
        #expect(prepared.files[0].stagedName == "s0001.jpg")
        #expect(prepared.manifest.sources[0].filename == "s0001.jpg")
        #expect(prepared.files[1].stagedName == "s0002.jpg")
        #expect(prepared.manifest.sources[1].filename == "s0002.jpg")

        // Verify HEIC converted upright and maps to exact same worker refpack_dims as original.
        let heicImage = try MediaEditor.orientedImage(Data(contentsOf: prepared.files[0].source))
        let cap = H3ReferenceBudget.shared.refpackShortEdgeCap
        let origHEICTarget = ReferenceTokenCalculator.refPackResizeArea(
            width: 1350, height: 1800, megapixels: 0.7, shortEdgeCap: cap
        )
        let prepHEICTarget = ReferenceTokenCalculator.refPackResizeArea(
            width: heicImage.width, height: heicImage.height, megapixels: 0.7, shortEdgeCap: cap
        )
        #expect(heicImage.width < heicImage.height)
        #expect(heicImage.width > origHEICTarget.width && heicImage.height > origHEICTarget.height)
        #expect(prepHEICTarget == origHEICTarget)

        // Verify white-cut PNG shrank dramatically (>10x on a multi-MB phone-scale PNG), kept pure white border,
        // and matches original pixels at RefPack target dimensions.
        let cutOrigSize = try #require(cutURL.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        let cutPrepSize = try #require(prepared.files[1].source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(cutOrigSize > 900_000)
        #expect(cutPrepSize < cutOrigSize / 10)
        let cutPrepImage = try MediaEditor.orientedImage(Data(contentsOf: prepared.files[1].source))
        let origCutTarget = ReferenceTokenCalculator.refPackResizeArea(
            width: 4032, height: 3024, megapixels: 0.7, shortEdgeCap: cap
        )
        #expect(ReferenceTokenCalculator.refPackResizeArea(
            width: cutPrepImage.width, height: cutPrepImage.height, megapixels: 0.7, shortEdgeCap: cap
        ) == origCutTarget)
        let cornerRGB = try sampleRGB(of: cutPrepImage, x: 4, y: 4)
        #expect(cornerRGB.r >= 250 && cornerRGB.g >= 250 && cornerRGB.b >= 250)

        // Compare original vs prepared when both are downscaled to RefPack target dimensions.
        let origOriented = try MediaEditor.orientedImage(Data(contentsOf: cutURL))
        let mae = try normalizedMAE(
            first: origOriented, second: cutPrepImage, targetWidth: origCutTarget.width,
            targetHeight: origCutTarget.height
        )
        #expect(mae < 0.015)

        // Prepared job input must encode cleanly well below Runpod's 9 MB limit.
        let encodedBytes = try ServerlessReferenceMediaPrep.estimatedRequestBytes(
            files: prepared.files, manifest: prepared.manifest
        )
        #expect(encodedBytes < RunPodServerless.maxRequestBytes / 3)
        _ = try GPUWorkspace.serverlessJobInput(files: prepared.files, manifest: prepared.manifest)
    }

    @Test func sixLargePhonePhotosAndVoiceClipFitUnderServerlessCap() async throws {
        let dir = temporaryTestDirectory("serverless-phone-set")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cutURL = dir.appendingPathComponent("violet-cut.png")
        try writeWhiteCutPNG(to: cutURL)
        let voiceURL = dir.appendingPathComponent("voice-10s.wav")
        try writeStereoWAV(to: voiceURL, sampleRate: 96000, seconds: 10.0)
        let setFiles = (1 ... 6).map { index in
            StagedReferenceInput(
                source: cutURL, stagedName: String(format: "s%04d.png", index),
                sampleID: "cut_\(index).png", isAudio: false
            )
        } + [StagedReferenceInput(source: voiceURL, stagedName: "a0001.wav", sampleID: "voice-10s.wav", isAudio: true)]
        let setSources = (1 ... 6).map { index in
            ReferenceAssetManifestSource(
                filename: String(format: "s%04d.png", index), kind: .image,
                maskFilename: nil, originalName: "cut_\(index).png"
            )
        } + [.init(filename: "a0001.wav", kind: .audio, maskFilename: nil, originalName: "voice-10s.wav")]
        let setManifest = makeManifest(role: .character, megapixels: 0.7, sources: setSources)
        #expect(try ServerlessReferenceMediaPrep.estimatedRequestBytes(
            files: setFiles, manifest: setManifest
        ) > RunPodServerless.maxRequestBytes)
        let preparedSet = try await ServerlessReferenceMediaPrep.prepare(files: setFiles, manifest: setManifest)
        defer { preparedSet.cleanup() }
        let preparedSetBytes = try ServerlessReferenceMediaPrep.estimatedRequestBytes(
            files: preparedSet.files, manifest: preparedSet.manifest
        )
        #expect(preparedSetBytes < RunPodServerless.maxRequestBytes / 3)
        _ = try GPUWorkspace.serverlessJobInput(files: preparedSet.files, manifest: preparedSet.manifest)
    }

    @Test func rotatedHighResClipPreparesToExactRefPackResolutionAndCausalGrid() async throws {
        let dir = temporaryTestDirectory("serverless-phone-video")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 1280x720 buffer with 90° CW rotation -> portrait 720x1280 (>0.7 MP), 45 frames @ 30 fps = 1.5 s.
        // At 24 fps -> 36 frames -> H3 causal grid 17n+5 snaps to 22 (trimTail) or 39 (padFinalFrame).
        let movURL = dir.appendingPathComponent("phone.mov")
        try await writeRotatedVideo(to: movURL, width: 1280, height: 720, fps: 30, frameCount: 45, rotate90: true)

        let rawFile = StagedReferenceInput(
            source: movURL, stagedName: "s0001.mov", sampleID: "phone.mov", isAudio: false
        )
        let expectedDims = ReferenceTokenCalculator.refPackResizeArea(
            width: 720, height: 1280, megapixels: 0.7, shortEdgeCap: nil
        )

        let trimManifest = makeManifest(
            role: .video, megapixels: 0.7, framePolicy: .trimTail,
            sources: [.init(filename: "s0001.mov", kind: .video, maskFilename: nil, originalName: "phone.mov")]
        )
        let trimmed = try await ServerlessReferenceMediaPrep.prepare(files: [rawFile], manifest: trimManifest)
        defer { trimmed.cleanup() }
        #expect(trimmed.files[0].stagedName == "s0001.mp4")
        let trimmedInfo = try await MediaEditor.videoInfo(url: trimmed.files[0].source)
        let trimmedTimeline = try await MediaEditor.videoTimeline(url: trimmed.files[0].source)
        #expect(trimmedInfo.width == expectedDims.width && trimmedInfo.height == expectedDims.height)
        #expect(!trimmedInfo.hasAudio)
        #expect(trimmedTimeline.times.count == 22)

        let padManifest = makeManifest(
            role: .video, megapixels: 0.7, framePolicy: .padFinalFrame,
            sources: [.init(filename: "s0001.mov", kind: .video, maskFilename: nil, originalName: "phone.mov")]
        )
        let padded = try await ServerlessReferenceMediaPrep.prepare(files: [rawFile], manifest: padManifest)
        defer { padded.cleanup() }
        let paddedTimeline = try await MediaEditor.videoTimeline(url: padded.files[0].source)
        #expect(paddedTimeline.times.count == 39)
    }

    @Test func preparedVisualDimensionsAlwaysPreserveWorkerRefPackGeometryAcrossAspectRatios() {
        let sizes = [
            (1080, 2400), // Non-idempotent at exact 576x1248 -> 576x1216 unless adjusted
            (2400, 1080),
            (4032, 3024),
            (3024, 4032),
            (3840, 2160),
            (2160, 3840),
            (2560, 1080),
            (2048, 2048),
            (1440, 1920),
        ]
        let cap = H3ReferenceBudget.shared.refpackShortEdgeCap
        for megapixels in [0.5, 0.7, 1.0] {
            for (width, height) in sizes {
                let expectedVideo = ReferenceTokenCalculator.refPackResizeArea(
                    width: width, height: height, megapixels: megapixels, shortEdgeCap: nil
                )
                let prepVideo = ServerlessReferenceMediaPrep.targetVideoDimensions(
                    width: width, height: height, megapixels: megapixels
                )
                #expect(prepVideo.width.isMultiple(of: 2) && prepVideo.height.isMultiple(of: 2))
                #expect(ReferenceTokenCalculator.refPackResizeArea(
                    width: prepVideo.width, height: prepVideo.height, megapixels: megapixels, shortEdgeCap: nil
                ) == expectedVideo)

                let expectedImage = ReferenceTokenCalculator.refPackResizeArea(
                    width: width, height: height, megapixels: megapixels, shortEdgeCap: cap
                )
                for oversample in [1.0, ServerlessReferenceMediaPrep.pictureOversampleFactor] {
                    let prepImage = ServerlessReferenceMediaPrep.targetImageDimensions(
                        width: width, height: height, megapixels: megapixels, oversample: oversample
                    )
                    #expect(ReferenceTokenCalculator.refPackResizeArea(
                        width: prepImage.width, height: prepImage.height, megapixels: megapixels, shortEdgeCap: cap
                    ) == expectedImage)
                }
            }
        }
    }

    @Test func largeVoiceClipsResampleTo32kHzAndShrinkIntoServerlessCap() async throws {
        let dir = temporaryTestDirectory("serverless-phone-audio")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        // 3 s 96 kHz stereo WAV (~2.3 MB) -> lossless 32 kHz 16-bit WAV (~384 KB).
        let mediumWAV = dir.appendingPathComponent("voice-short.wav")
        try writeStereoWAV(to: mediumWAV, sampleRate: 96000, seconds: 3.0)
        let mediumManifest = makeManifest(
            role: .audio, megapixels: 0.7,
            sources: [.init(filename: "a0001.wav", kind: .audio, maskFilename: nil, originalName: "voice-short.wav")]
        )
        let preparedShort = try await ServerlessReferenceMediaPrep.prepare(
            files: [.init(source: mediumWAV, stagedName: "a0001.wav", sampleID: "voice-short.wav", isAudio: true)],
            manifest: mediumManifest
        )
        defer { preparedShort.cleanup() }
        #expect(preparedShort.files[0].stagedName == "a0001.wav")
        let shortAudit = try AudioReferenceAudit.inspect(url: preparedShort.files[0].source)
        #expect(shortAudit.sampleRate == 32000 && abs(shortAudit.durationSeconds - 3.0) < 0.05)

        // 12 s 96 kHz stereo WAV (~9.2 MB, over the 9 MB cap!) -> 32 kHz AAC .m4a (~300 KB).
        let longWAV = dir.appendingPathComponent("voice-long.wav")
        try writeStereoWAV(to: longWAV, sampleRate: 96000, seconds: 12.0)
        let longManifest = makeManifest(
            role: .audio, megapixels: 0.7,
            sources: [.init(filename: "a0001.wav", kind: .audio, maskFilename: nil, originalName: "voice-long.wav")]
        )
        let preparedLong = try await ServerlessReferenceMediaPrep.prepare(
            files: [.init(source: longWAV, stagedName: "a0001.wav", sampleID: "voice-long.wav", isAudio: true)],
            manifest: longManifest
        )
        defer { preparedLong.cleanup() }
        #expect(preparedLong.files[0].stagedName == "a0001.m4a")
        #expect(preparedLong.manifest.sources[0].filename == "a0001.m4a")
        let longPrepSize = try #require(preparedLong.files[0].source.resourceValues(forKeys: [.fileSizeKey]).fileSize)
        #expect(longPrepSize < 500 * 1024)
        let longAudit = try AudioReferenceAudit.inspect(url: preparedLong.files[0].source)
        #expect(longAudit.sampleRate == 32000 && abs(longAudit.durationSeconds - 12.0) < 0.2)
    }

    @Test func refusalAfterPreparationNamesTheLargestCulpritFile() throws {
        let dir = temporaryTestDirectory("serverless-culprit-refusal")
        defer { try? FileManager.default.removeItem(at: dir) }
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let small = dir.appendingPathComponent("portrait.jpg")
        let huge = dir.appendingPathComponent("hallway_4k.mp4")
        try Data(repeating: 1, count: 1024).write(to: small)
        try Data(repeating: 2, count: 40000).write(to: huge)

        let files = [
            StagedReferenceInput(source: small, stagedName: "s0001.jpg", sampleID: "portrait.jpg", isAudio: false),
            StagedReferenceInput(source: huge, stagedName: "s0002.mp4", sampleID: "hallway_4k.mp4", isAudio: false),
        ]
        let manifest = makeManifest(
            role: .reference, megapixels: 0.7,
            sources: [
                .init(filename: "s0001.jpg", kind: .image, maskFilename: nil, originalName: "portrait.jpg"),
                .init(filename: "s0002.mp4", kind: .video, maskFilename: nil, originalName: "hallway_4k.mp4"),
            ]
        )

        do {
            _ = try GPUWorkspace.serverlessJobInput(files: files, manifest: manifest, maxRequestBytes: 20000)
            Issue.record("Expected oversized prepared set to be refused")
        } catch {
            #expect(error.localizedDescription.contains("hallway_4k.mp4"))
        }
    }
}

extension ServerlessReferenceMediaPrepTests {
    // MARK: - Helpers

    private func makeManifest(
        role: RefPackRole,
        megapixels: Double,
        framePolicy: RefPackVideoFramePolicy = .padFinalFrame,
        sources: [ReferenceAssetManifestSource]
    ) -> ReferenceAssetManifest {
        ReferenceAssetManifest(
            slug: "violet",
            name: "Violet",
            trigger: nil,
            role: role,
            conceptType: role.refModConceptType,
            description: "Test reference",
            formats: ["refpack"],
            referenceMegapixels: megapixels,
            videoFramePolicy: framePolicy,
            sources: sources
        )
    }

    private func writeWhiteCutPNG(to url: URL) throws {
        let width = 4032, height = 3024
        let tileSize = 128
        var tilePixels = [UInt8](repeating: 255, count: tileSize * tileSize * 4)
        for y in 0 ..< tileSize {
            let rowHash = UInt32(truncatingIfNeeded: y) &* 19_349_663
            for x in 0 ..< tileSize {
                let hash = (UInt32(truncatingIfNeeded: x) &* 73_856_093 ^ rowHash) >> 13
                let offset = (y * tileSize + x) * 4
                tilePixels[offset] = UInt8(160 + Int(hash & 63))
                tilePixels[offset + 1] = UInt8(160 + Int((hash >> 6) & 63))
                tilePixels[offset + 2] = UInt8(160 + Int((hash >> 12) & 63))
                tilePixels[offset + 3] = 255
            }
        }
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let tileProvider = CGDataProvider(data: Data(tilePixels) as CFData),
              let tile = CGImage(
                  width: tileSize, height: tileSize, bitsPerComponent: 8, bitsPerPixel: 32,
                  bytesPerRow: tileSize * 4, space: colorSpace,
                  bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                  provider: tileProvider, decode: nil, shouldInterpolate: false, intent: .defaultIntent
              ),
              let ctx = CGContext(
                  data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                  space: colorSpace, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
              ),
              let gradient = CGGradient(
                  colorsSpace: colorSpace,
                  colors: [
                      CGColor(colorSpace: colorSpace, components: [0.22, 0.35, 0.85, 1])!,
                      CGColor(colorSpace: colorSpace, components: [0.88, 0.52, 0.28, 1])!,
                  ] as CFArray,
                  locations: [0, 1]
              ) else {
            throw StudioError.message("Could not create test image context.")
        }
        ctx.setFillColor(red: 1, green: 1, blue: 1, alpha: 1)
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let insetX = width / 5
        let insetY = height / 5
        ctx.clip(to: CGRect(x: insetX, y: insetY, width: width - 2 * insetX, height: height - 2 * insetY))
        ctx.draw(tile, in: CGRect(x: 0, y: 0, width: tileSize, height: tileSize), byTiling: true)
        ctx.setBlendMode(.multiply)
        ctx.drawLinearGradient(
            gradient,
            start: CGPoint(x: insetX, y: insetY),
            end: CGPoint(x: width - insetX, y: height - insetY),
            options: []
        )
        guard let image = ctx.makeImage(),
              let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw StudioError.message("Could not create test image destination.")
        }
        let props: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        CGImageDestinationAddImage(dest, image, props as CFDictionary)
        guard CGImageDestinationFinalize(dest) else {
            throw StudioError.message("Could not finalize test image.")
        }
    }

    private func sampleRGB(of image: CGImage, x: Int, y: Int) throws -> (r: UInt8, g: UInt8, b: UInt8) {
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let ctx = CGContext(
            data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { throw StudioError.message("Could not sample pixel.") }
        ctx.draw(image, in: CGRect(x: -x, y: -(image.height - 1 - y), width: image.width, height: image.height))
        return (pixel[0], pixel[1], pixel[2])
    }

    private func normalizedMAE(
        first: CGImage,
        second: CGImage,
        targetWidth: Int,
        targetHeight: Int
    ) throws -> Double {
        let a = try renderRGBBytes(first, width: targetWidth, height: targetHeight)
        let b = try renderRGBBytes(second, width: targetWidth, height: targetHeight)
        var sum = 0.0
        for index in stride(from: 0, to: a.count, by: 4) {
            sum += abs(Double(a[index]) - Double(b[index]))
            sum += abs(Double(a[index + 1]) - Double(b[index + 1]))
            sum += abs(Double(a[index + 2]) - Double(b[index + 2]))
        }
        return sum / (Double(targetWidth * targetHeight * 3) * 255.0)
    }

    private func renderRGBBytes(_ image: CGImage, width: Int, height: Int) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: width * height * 4)
        guard let ctx = CGContext(
            data: &bytes, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        ) else { throw StudioError.message("Could not render comparison bytes.") }
        ctx.interpolationQuality = .high
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        return bytes
    }

    private func writeRotatedVideo(
        to url: URL,
        width: Int,
        height: Int,
        fps: Int32,
        frameCount: Int,
        rotate90: Bool
    ) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
        ])
        if rotate90 {
            input.transform = CGAffineTransform(rotationAngle: .pi / 2)
        }
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: width,
                kCVPixelBufferHeightKey as String: height,
            ]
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
            _ = CVPixelBufferCreate(kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixelBuffer = try #require(buffer)
            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
                memset(base, Int32((index * 5 + 30) % 240), CVPixelBufferGetBytesPerRow(pixelBuffer) * height)
            }
            CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
            let pts = CMTime(value: CMTimeValue(index), timescale: fps)
            #expect(adaptor.append(pixelBuffer, withPresentationTime: pts))
        }
        input.markAsFinished()
        await writer.finishWriting()
        if let error = writer.error { throw error }
    }

    private func writeStereoWAV(to url: URL, sampleRate: Double, seconds: Double) throws {
        let format = try #require(AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 2))
        let total = Int((seconds * sampleRate).rounded())
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(total)))
        buffer.frameLength = AVAudioFrameCount(total)
        let left = try #require(buffer.floatChannelData)[0]
        let right = try #require(buffer.floatChannelData)[1]
        for index in 0 ..< total {
            let phase = Float(index) * 2 * .pi / Float(sampleRate)
            left[index] = 0.4 * sin(phase * 440)
            right[index] = 0.4 * sin(phase * 660)
        }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 2,
            AVLinearPCMBitDepthKey: 24,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
        let file = try AVAudioFile(
            forWriting: url, settings: settings, commonFormat: .pcmFormatFloat32, interleaved: false
        )
        try file.write(from: buffer)
    }
}
