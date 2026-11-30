import AppKit
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import os
import SwiftUI
import Testing

actor AsyncGate {
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var opened = false

    func wait() async {
        if opened { return }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func open() {
        opened = true
        let pending = waiters
        waiters.removeAll()
        for waiter in pending {
            waiter.resume()
        }
    }
}

private struct FaceScanStats: Sendable {
    var prepares = 0
    var chunks = 0
    var dirs: Set<URL> = []
}

@Suite("Apple Photos library browser and import")
@MainActor
struct ApplePhotosLibraryTests {
    @Test func catalogBuilderFiltersEmptySmartAlbumsAndPreservesNestedFolders() {
        let catalog = PhotoLibraryCatalogBuilder.build(
            smartAlbums: [
                PhotoLibrarySmartAlbumEntry(
                    id: "smart-recents", title: nil, fallbackTitle: "Recents", systemImage: "clock", assetCount: 42
                ),
                PhotoLibrarySmartAlbumEntry(
                    id: "smart-empty", title: "Selfies", fallbackTitle: "Selfies",
                    systemImage: "person.crop.square", assetCount: 0
                ),
                PhotoLibrarySmartAlbumEntry(
                    id: "smart-fav", title: "  Favorites ", fallbackTitle: "Favorites",
                    systemImage: "heart", assetCount: 7
                ),
                PhotoLibrarySmartAlbumEntry(
                    id: "smart-fav", title: "Duplicate", fallbackTitle: "Favorites",
                    systemImage: "heart", assetCount: 9
                ),
            ],
            userNodes: [
                .folder(id: "folder-work", title: "Work", children: [
                    .folder(id: "folder-2026", title: nil, children: [
                        .album(id: "album-iceland", title: "Iceland", assetCount: 12, systemImage: "photo"),
                        .album(id: "album-empty", title: "Empty", assetCount: 0, systemImage: "photo"),
                    ]),
                    .album(id: "album-studio", title: "Studio", assetCount: 5, systemImage: "photo"),
                ]),
                .album(id: "album-loose", title: "  ", assetCount: 3, systemImage: "photo"),
            ]
        )

        #expect(catalog.smartAlbums.map(\.id) == ["smart-recents", "smart-fav"])
        #expect(catalog.smartAlbums.map(\.title) == ["Recents", "Favorites"])
        #expect(catalog.defaultAlbum?.id == "smart-recents")
        #expect(catalog.userItems.count == 2)

        let work = catalog.userItems[0]
        #expect(work.isFolder)
        #expect(work.assetCount == 17)
        #expect(work.children[0].title == "Untitled folder")
        #expect(work.children[0].assetCount == 12)
        #expect(catalog.userItems[1].title == "Untitled album")
        #expect(catalog.album(id: "album-iceland")?.title == "Iceland")
        #expect(catalog.album(id: "folder-work") == nil)

        let noSmart = PhotoLibraryCatalog(smartAlbums: [], userItems: catalog.userItems)
        #expect(noSmart.defaultAlbum?.id == "album-iceland")
    }

    @Test func authorizationStatesGateCatalogAccessAndHandleGrantAndLimited() async {
        let album = PhotoLibraryAlbum(
            id: "recents", title: "Recents", kind: .smartAlbum, systemImage: "clock", assetCount: 2
        )
        let assets = [
            PhotoLibraryAsset(id: "a1", mediaType: .image, pixelWidth: 800, pixelHeight: 600),
            PhotoLibraryAsset(id: "a2", mediaType: .video, pixelWidth: 1920, pixelHeight: 1080, duration: 12),
        ]
        let catalog = PhotoLibraryCatalog(smartAlbums: [album], userItems: [])

        for blocked in [PhotoLibraryAuthorization.denied, .restricted] {
            let client = FakePhotoLibraryClient(
                authorization: blocked, catalog: catalog, assetsByAlbum: ["recents": assets]
            )
            let model = ApplePhotosBrowserModel(client: client)
            await model.loadIfAuthorized()
            #expect(!model.authorization.canBrowse)
            #expect(client.snapshot.fetchCatalogCount == 0)
            #expect(model.assets.isEmpty)
        }

        let promptClient = FakePhotoLibraryClient(
            authorization: .notDetermined,
            authorizationAfterRequest: .authorized,
            catalog: catalog,
            assetsByAlbum: ["recents": assets]
        )
        let promptModel = ApplePhotosBrowserModel(client: promptClient)
        await promptModel.loadIfAuthorized()
        #expect(promptClient.snapshot.fetchCatalogCount == 0)
        await promptModel.requestAccess()
        #expect(promptModel.authorization == .authorized)
        #expect(promptClient.snapshot.fetchCatalogCount == 1)
        #expect(promptModel.loadedAlbumID == "recents")
        #expect(promptModel.assets.count == 2)
        #expect(promptClient.snapshot.startedCachingIDs.first == ["a1", "a2"])

        let limitedClient = FakePhotoLibraryClient(
            authorization: .limited, catalog: catalog, assetsByAlbum: ["recents": assets]
        )
        let limitedModel = ApplePhotosBrowserModel(client: limitedClient)
        await limitedModel.loadIfAuthorized()
        #expect(limitedModel.authorization == .limited)
        #expect(limitedModel.assets.count == 2)
    }

    @Test func multiSelectMediaFilterAndAlbumSwitchingStayConsistent() async {
        let first = PhotoLibraryAlbum(
            id: "trip", title: "Trip", kind: .userAlbum, systemImage: "photo", assetCount: 3
        )
        let second = PhotoLibraryAlbum(
            id: "favorites", title: "Favorites", kind: .smartAlbum, systemImage: "heart", assetCount: 1
        )
        let folder = PhotoLibraryAlbum(
            id: "folder-1", title: "Trips", kind: .folder, systemImage: "folder", assetCount: 3, children: [first]
        )
        let tripAssets = [
            PhotoLibraryAsset(id: "p1", mediaType: .image, pixelWidth: 1000, pixelHeight: 800),
            PhotoLibraryAsset(id: "v1", mediaType: .video, pixelWidth: 1920, pixelHeight: 1080, duration: 9),
            PhotoLibraryAsset(id: "p2", mediaType: .image, pixelWidth: 1200, pixelHeight: 900, isFavorite: true),
        ]
        let favAssets = [
            PhotoLibraryAsset(id: "f1", mediaType: .image, pixelWidth: 1200, pixelHeight: 900, isFavorite: true),
        ]
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [second], userItems: [folder]),
            assetsByAlbum: ["trip": tripAssets, "favorites": favAssets]
        )
        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()
        await model.selectAlbum("trip")
        #expect(model.loadedAlbumID == "trip")
        #expect(model.filteredAssets.map(\.id) == ["p1", "v1", "p2"])

        model.mediaFilter = .photos
        #expect(model.filteredAssets.map(\.id) == ["p1", "p2"])
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["p1", "p2"])
        #expect(model.allVisibleSelected)

        model.mediaFilter = .videos
        #expect(model.filteredAssets.map(\.id) == ["v1"])
        model.toggleSelection(for: "v1")
        #expect(model.selectedAssetsInOrder.map(\.id) == ["p1", "v1", "p2"])
        model.toggleSelection(for: "p1")
        #expect(model.selectedAssetsInOrder.map(\.id) == ["v1", "p2"])

        await model.selectAlbum("folder-1")
        #expect(model.loadedAlbumID == "trip")
        #expect(model.selectedAssetIDs == ["v1", "p2"])

        await model.selectAlbum("favorites")
        #expect(model.loadedAlbumID == "favorites")
        #expect(model.selectedAssetIDs.isEmpty)
        model.mediaFilter = .all
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["f1"])
        model.clearSelection()
        #expect(model.selectedAssetIDs.isEmpty)
        model.cleanup()
        #expect(client.snapshot.stoppedCachingAllCount == 1)
    }

    @Test func browserSheetRendersStatesOffscreenWithoutTouchingRealPhotosLibrary() throws {
        let thumb = try MediaFixtures.image(width: 120, height: 90)
        let album = PhotoLibraryAlbum(
            id: "recents", title: "Recents", kind: .smartAlbum, systemImage: "clock", assetCount: 1
        )
        let asset = PhotoLibraryAsset(id: "a1", mediaType: .image, pixelWidth: 120, pixelHeight: 90)
        let session = makeTestSession(preferences: isolatedDefaults())

        for auth in [PhotoLibraryAuthorization.notDetermined, .denied, .authorized] {
            let client = FakePhotoLibraryClient(
                authorization: auth,
                catalog: PhotoLibraryCatalog(smartAlbums: [album], userItems: []),
                assetsByAlbum: ["recents": [asset]],
                thumbnails: ["a1": thumb]
            )
            let sheet = ApplePhotosBrowserSheet(session: session, client: client)
                .environment(\.colorScheme, auth == .denied ? .dark : .light)
                .frame(width: 840, height: 580)
            let host = NSHostingView(rootView: sheet)
            host.frame = CGRect(x: 0, y: 0, width: 840, height: 580)
            host.layoutSubtreeIfNeeded()
            #expect(host.bounds.size == CGSize(width: 840, height: 580))
        }
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ApplePhotosLibraryTests.\(UUID())")!
    }
}

extension ApplePhotosLibraryTests {
    @Test func delayedOutOfOrderAlbumSwitchesKeepProvenanceBoundToLoadedAlbum() async throws {
        let directory = temporaryTestDirectory("apple-photos-album-race")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytesA = try MediaEditor.png(MediaFixtures.image(width: 64, height: 64))
        let bytesC = try MediaEditor.png(MediaFixtures.image(width: 96, height: 72))

        let albumA = PhotoLibraryAlbum(id: "A", title: "Album A", kind: .userAlbum, systemImage: "photo", assetCount: 1)
        let albumB = PhotoLibraryAlbum(id: "B", title: "Album B", kind: .userAlbum, systemImage: "photo", assetCount: 1)
        let albumC = PhotoLibraryAlbum(id: "C", title: "Album C", kind: .userAlbum, systemImage: "photo", assetCount: 1)
        let assetA = PhotoLibraryAsset(id: "a-img", mediaType: .image, pixelWidth: 64, pixelHeight: 64)
        let assetB = PhotoLibraryAsset(id: "b-img", mediaType: .image, pixelWidth: 80, pixelHeight: 60)
        let assetC = PhotoLibraryAsset(id: "c-img", mediaType: .image, pixelWidth: 96, pixelHeight: 72)

        let gateBStarted = AsyncGate(), gateBRelease = AsyncGate()
        let gateCStarted = AsyncGate(), gateCRelease = AsyncGate()
        let bSawCancel = OSAllocatedUnfairLock(initialState: false)
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [], userItems: [albumA, albumB, albumC]),
            assetsByAlbum: ["A": [assetA]],
            fetchHooks: [
                "B": {
                    await gateBStarted.open()
                    await gateBRelease.wait()
                    bSawCancel.withLock { $0 = Task.isCancelled }
                    return [assetB]
                },
                "C": {
                    await gateCStarted.open()
                    await gateCRelease.wait()
                    return [assetC]
                },
            ],
            exports: [
                "a-img": { PickedPhoto(content: .image(bytesA), suggestedName: "from-a.png") },
                "c-img": { PickedPhoto(content: .image(bytesC), suggestedName: "from-c.png") },
            ]
        )

        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()
        #expect(model.loadedAlbumID == "A")
        model.selectAllVisible()
        #expect(model.importPayload()?.albumTitle == "Album A")

        model.startSelectingAlbum("B")
        await gateBStarted.wait()
        #expect(model.loadingAssets && model.loadedAlbumID == nil && !model.canImport)
        model.selectAllVisible()
        #expect(model.selectedAssetIDs.isEmpty)

        model.startSelectingAlbum("C")
        await gateCStarted.wait()
        await gateBRelease.open()
        try await Task.sleep(for: .milliseconds(25))
        #expect(bSawCancel.withLock { $0 } && model.loadingAssets && model.loadedAlbumID == nil && model.assets.isEmpty)

        await gateCRelease.open()
        while model.loadingAssets {
            await Task.yield()
        }
        #expect(model.loadedAlbumID == "C" && model.loadedAlbumTitle == "Album C")
        #expect(model.assets.map(\.id) == ["c-img"])
        #expect(!client.snapshot.startedCachingIDs.contains(["b-img"]))

        model.selectAllVisible()
        let payload = try #require(model.importPayload())
        #expect(payload.albumTitle == "Album C" && payload.assets.map(\.id) == ["c-img"])

        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))
        session.importPhotoLibraryAssets(payload.assets, albumTitle: payload.albumTitle, using: client)
        await session.task?.value
        session.stopImageAnalysis()

        let project = try #require(session.project)
        let imported = try #require(project.images.first)
        #expect(project.images.count == 1 && imported.id.hasPrefix("from-c-"))
        #expect(project.mediaState.origins[imported.id] == "Apple Photos · Album C")
        let reopened = try await StudioProject.open(at: project.directory)
        #expect(reopened.mediaState.origins[imported.id] == "Apple Photos · Album C")
    }

    @Test func lateFetchAfterDismissalNeverRestartsThumbnailCaching() async throws {
        let album = PhotoLibraryAlbum(
            id: "slow", title: "Slow", kind: .userAlbum, systemImage: "photo", assetCount: 1
        )
        let asset = PhotoLibraryAsset(id: "late-1", mediaType: .image, pixelWidth: 80, pixelHeight: 60)
        let started = AsyncGate()
        let release = AsyncGate()
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [], userItems: [album]),
            fetchHooks: [
                "slow": {
                    await started.open()
                    await release.wait()
                    return [asset]
                },
            ]
        )
        let model = ApplePhotosBrowserModel(client: client)
        let loadTask = Task { await model.loadIfAuthorized() }
        await started.wait()

        model.cleanup()
        await release.open()
        await loadTask.value
        try await Task.sleep(for: .milliseconds(25))

        #expect(model.assets.isEmpty)
        #expect(model.loadedAlbumID == nil)
        #expect(client.snapshot.startedCachingIDs.isEmpty)
        #expect(client.snapshot.stoppedCachingAllCount == 1)
    }

    @Test func onDeviceFaceMatchPreparesReferenceOnceReportsUnavailableAndCleansTempFiles() async throws {
        let thumb = try MediaFixtures.image(width: 96, height: 96)
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", kind: .userAlbum, systemImage: "photo", assetCount: 5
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

        await model.matchFaces(trigger: "NORA7", referenceURL: refURL, scanClient: scanClient, chunkSize: 2)
        let recorded = stats.withLock { $0 }
        #expect(recorded.prepares == 1)
        #expect(recorded.chunks == 3)
        #expect(model.faceMatchError == nil)
        #expect(model.faceMatchOnly)
        #expect(model.faceMatchScoredCount == 3)
        #expect(model.faceMatchUnavailableCount == 2)
        #expect(model.filteredAssets.map(\.id) == ["group", "solo"])
        #expect(model.faceMatchMessage == "2 of 3 scored items matched NORA7 (2 unavailable).")
        for dir in recorded.dirs {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func onDeviceFaceMatchWithAllUnavailableThumbnailsReportsUnavailable() async {
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", kind: .userAlbum, systemImage: "photo", assetCount: 3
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
        await offlineModel.matchFaces(
            trigger: "NORA7", referenceURL: URL(fileURLWithPath: "/tmp/ref-nora.png"), scanClient: offlineScan
        )
        #expect(offlineChunks.withLock { $0 } == 0)
        #expect(offlineModel.faceMatchScoredCount == 0)
        #expect(offlineModel.faceMatchUnavailableCount == 3)
        #expect(offlineModel.faceMatchMessage?.contains("Could not load thumbnails for 3 items") == true)
        #expect(offlineModel.faceMatchMessage?.contains("No clear matches") == false)
    }

    @Test func supersededFaceMatchFinishingLateNeverClearsNewerScan() async throws {
        let thumb = try MediaFixtures.image(width: 96, height: 96)
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", kind: .userAlbum, systemImage: "photo", assetCount: 1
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

        model.startFaceMatch(trigger: "ALICE1", referenceURL: URL(fileURLWithPath: "/tmp/ref-a.png"), scanClient: scanA)
        await scanAStarted.wait()

        model.startFaceMatch(trigger: "BOB2", referenceURL: URL(fileURLWithPath: "/tmp/ref-b.png"), scanClient: scanB)
        await scanBStarted.wait()

        await scanARelease.open()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(25))

        #expect(model.matchingFaces)
        #expect(model.faceMatchTrigger == "BOB2")
        #expect(model.faceMatchMessage == nil)

        await scanBRelease.open()
        while model.matchingFaces {
            await Task.yield()
        }
        #expect(model.faceMatchTrigger == "BOB2")
        #expect(model.faceMatchScores == ["p1": 0.71])
        #expect(model.faceMatchMessage == "1 of 1 scored item matched BOB2.")
    }

    private nonisolated static func faceResult(_ entries: [FaceIdentityScore]) -> FaceRecognitionResult {
        FaceRecognitionResult(faces: entries.map { RecognizedFace(box: .zero, scores: [$0]) })
    }
}
