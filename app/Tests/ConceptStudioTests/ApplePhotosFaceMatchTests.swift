@testable import ConceptStudio
import Foundation
import os
import Testing

private struct FaceScanStats: Sendable {
    var prepares = 0
    var chunks = 0
    var dirs: Set<URL> = []
}

extension ApplePhotosLibraryTests {
    @Test func onDeviceFaceMatchPreparesReferenceOnceReportsUnavailableAndCleansTempFiles() async throws {
        let thumb = try MediaFixtures.image(width: 96, height: 96)
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", systemImage: "photo", assetCount: 5
        )
        let assets = [
            PhotoLibraryAsset(id: "solo", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "missing-1", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "group", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "missing-2", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "other", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
        ]
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [album], userItems: []),
            assetsByAlbum: ["portraits": assets],
            thumbnails: ["solo": thumb, "group": thumb, "other": thumb]
        )
        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()

        let stats = OSAllocatedUnfairLock(initialState: FaceScanStats())
        let refURL = URL(fileURLWithPath: "/tmp/ref-nora.png")
        let scanClient = PhotoLibraryFaceScanClient(
            prepare: { references in
                #expect(references == ["NORA7": refURL])
                stats.withLock { $0.prepares += 1 }
                return PreparedFaceReferences(embeddings: ["NORA7": [1]], warnings: [:])
            },
            recognizeChunk: { urls, _ in
                stats.withLock { $0.chunks += 1 }
                var samples: [String: FaceRecognitionResult] = [:]
                for url in urls {
                    stats.withLock { _ = $0.dirs.insert(url.deletingLastPathComponent()) }
                    #expect(FileManager.default.fileExists(atPath: url.path))
                    switch url.lastPathComponent {
                    case "thumb-0.jpg":
                        samples[url.lastPathComponent] = Self.faceResult([
                            FaceIdentityScore(trigger: "NORA7", similarity: 0.62, band: .match),
                        ])
                    case "thumb-2.jpg":
                        samples[url.lastPathComponent] = Self.faceResult([
                            FaceIdentityScore(trigger: "NORA7", similarity: 0.14, band: .noMatch),
                            FaceIdentityScore(trigger: "NORA7", similarity: 0.78, band: .match),
                        ])
                    default:
                        samples[url.lastPathComponent] = Self.faceResult([
                            FaceIdentityScore(trigger: "NORA7", similarity: 0.21, band: .noMatch),
                        ])
                    }
                }
                return FaceRecognitionBatch(samples: samples, referenceWarnings: [:])
            }
        )

        await model.startFaceMatch(trigger: "NORA7", referenceURL: refURL, scanClient: scanClient, chunkSize: 2)?.value
        let recorded = stats.withLock { $0 }
        #expect(recorded.prepares == 1)
        #expect(recorded.chunks == 3)
        #expect(model.faceMatchError == nil)
        #expect(model.faceMatchOnly)
        #expect(model.faceMatch?.scoredCount == 3)
        #expect(model.faceMatch?.unavailableCount == 2)
        #expect(model.filteredAssets.map(\.id) == ["group", "solo"])
        #expect(model.faceMatchMessage == "2 of 3 scored items matched NORA7 (2 unavailable).")
        for dir in recorded.dirs {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func onDeviceFaceMatchWithAllUnavailableThumbnailsReportsUnavailable() async {
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", systemImage: "photo", assetCount: 3
        )
        let assets = (1 ... 3).map {
            PhotoLibraryAsset(id: "missing-\($0)", mediaType: .image, pixelWidth: 96, pixelHeight: 96)
        }
        let offlineClient = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [album], userItems: []),
            assetsByAlbum: ["portraits": assets],
            thumbnails: [:]
        )
        let offlineModel = ApplePhotosBrowserModel(client: offlineClient)
        await offlineModel.loadIfAuthorized()
        let offlineChunks = OSAllocatedUnfairLock(initialState: 0)
        let offlineScan = PhotoLibraryFaceScanClient(
            prepare: { _ in PreparedFaceReferences(embeddings: ["NORA7": [1]], warnings: [:]) },
            recognizeChunk: { _, _ in
                offlineChunks.withLock { $0 += 1 }
                return FaceRecognitionBatch(samples: [:], referenceWarnings: [:])
            }
        )
        await offlineModel.startFaceMatch(
            trigger: "NORA7", referenceURL: URL(fileURLWithPath: "/tmp/ref-nora.png"), scanClient: offlineScan
        )?.value
        #expect(offlineChunks.withLock { $0 } == 0)
        #expect(offlineModel.faceMatch?.scoredCount == 0)
        #expect(offlineModel.faceMatch?.unavailableCount == 3)
        #expect(offlineModel.faceMatchMessage?.contains("Could not load thumbnails for 3 items") == true)
        #expect(offlineModel.faceMatchMessage?.contains("No clear matches") == false)
    }

    @Test func cancelledFinalThumbnailSkipsFaceRecognition() async throws {
        let started = AsyncGate(), release = AsyncGate()
        let thumb = try MediaFixtures.image(width: 96, height: 96)
        let asset = PhotoLibraryAsset(id: "portrait", mediaType: .image, pixelWidth: 96, pixelHeight: 96)
        let album = PhotoLibraryAlbum(id: "A", title: "A", systemImage: "photo", assetCount: 1)
        let client = FakePhotoLibraryClient(
            catalog: PhotoLibraryCatalog(smartAlbums: [], userItems: [album]), assetsByAlbum: ["A": [asset]],
            thumbnailHook: { _ in
                await started.open()
                await release.wait()
                return thumb
            }
        )
        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()
        let called = OSAllocatedUnfairLock(initialState: false)
        let scan = PhotoLibraryFaceScanClient(
            prepare: { _ in PreparedFaceReferences(embeddings: ["NORA7": [1]], warnings: [:]) },
            recognizeChunk: { _, _ in
                called.withLock { $0 = true }
                return FaceRecognitionBatch(samples: [:], referenceWarnings: [:])
            }
        )
        let task = model.startFaceMatch(trigger: "NORA7", referenceURL: URL(filePath: "/ref.jpg"), scanClient: scan)
        await started.wait()
        model.cancelFaceMatch()
        await release.open()
        await task?.value
        #expect(!called.withLock { $0 })
        #expect(model.faceMatchMessage == "Face matching cancelled.")
    }

    @Test func supersededFaceMatchFinishingLateNeverClearsNewerScan() async throws {
        let thumb = try MediaFixtures.image(width: 96, height: 96)
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", systemImage: "photo", assetCount: 1
        )
        let asset = PhotoLibraryAsset(id: "p1", mediaType: .image, pixelWidth: 96, pixelHeight: 96)
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [album], userItems: []),
            assetsByAlbum: ["portraits": [asset]],
            thumbnails: ["p1": thumb]
        )
        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()

        let scanAStarted = AsyncGate()
        let scanARelease = AsyncGate()
        let scanBStarted = AsyncGate()
        let scanBRelease = AsyncGate()

        let scanA = PhotoLibraryFaceScanClient(
            prepare: { _ in
                await scanAStarted.open()
                await scanARelease.wait()
                throw CancellationError()
            },
            recognizeChunk: { _, _ in FaceRecognitionBatch(samples: [:], referenceWarnings: [:]) }
        )
        let scanB = PhotoLibraryFaceScanClient(
            prepare: { _ in
                await scanBStarted.open()
                await scanBRelease.wait()
                return PreparedFaceReferences(embeddings: ["BOB2": [1]], warnings: [:])
            },
            recognizeChunk: { urls, _ in
                var samples: [String: FaceRecognitionResult] = [:]
                for url in urls {
                    samples[url.lastPathComponent] = Self.faceResult([
                        FaceIdentityScore(trigger: "BOB2", similarity: 0.71, band: .match),
                    ])
                }
                return FaceRecognitionBatch(samples: samples, referenceWarnings: [:])
            }
        )

        let scanATask = model.startFaceMatch(
            trigger: "ALICE1", referenceURL: URL(fileURLWithPath: "/tmp/ref-a.png"), scanClient: scanA
        )
        await scanAStarted.wait()

        let scanBTask = model.startFaceMatch(
            trigger: "BOB2", referenceURL: URL(fileURLWithPath: "/tmp/ref-b.png"), scanClient: scanB
        )
        await scanBStarted.wait()

        await scanARelease.open()
        await scanATask?.value

        #expect(model.matchingFaces)
        #expect(model.faceMatchTrigger == "BOB2")
        #expect(model.faceMatchMessage == nil)

        await scanBRelease.open()
        await scanBTask?.value
        #expect(model.faceMatchTrigger == "BOB2")
        #expect(model.faceMatch?.matchedScores == ["p1": 0.71])
        #expect(model.faceMatchMessage == "1 of 1 scored item matched BOB2.")
    }

    private nonisolated static func faceResult(_ entries: [FaceIdentityScore]) -> FaceRecognitionResult {
        FaceRecognitionResult(faces: entries.map { RecognizedFace(box: .zero, scores: [$0]) })
    }
}
