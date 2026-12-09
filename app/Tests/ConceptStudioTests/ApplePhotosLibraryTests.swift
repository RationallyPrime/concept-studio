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

@Suite("Apple Photos library browser and import")
@MainActor
struct ApplePhotosLibraryTests {
    @Test func catalogFiltersEmptySmartAlbumsAndPreservesNestedFolders() {
        let catalog = PhotoLibraryCatalog(
            smartAlbums: [
                PhotoLibraryAlbum(
                    id: "smart-recents", title: nil, systemImage: "clock", assetCount: 42, fallbackTitle: "Recents"
                ),
                PhotoLibraryAlbum(
                    id: "smart-empty", title: "Selfies",
                    systemImage: "person.crop.square", assetCount: 0, fallbackTitle: "Selfies"
                ),
                PhotoLibraryAlbum(
                    id: "smart-fav", title: "  Favorites ",
                    systemImage: "heart", assetCount: 7, fallbackTitle: "Favorites"
                ),
                PhotoLibraryAlbum(
                    id: "smart-fav", title: "Duplicate",
                    systemImage: "heart", assetCount: 9, fallbackTitle: "Favorites"
                ),
            ],
            userItems: [
                PhotoLibraryAlbum(folderID: "folder-work", title: "Work", children: [
                    PhotoLibraryAlbum(folderID: "folder-2026", title: nil, children: [
                        PhotoLibraryAlbum(id: "album-iceland", title: "Iceland", systemImage: "photo", assetCount: 12),
                        PhotoLibraryAlbum(id: "album-empty", title: "Empty", systemImage: "photo", assetCount: 0),
                    ]),
                    PhotoLibraryAlbum(id: "album-studio", title: "Studio", systemImage: "photo", assetCount: 5),
                    PhotoLibraryAlbum(id: "album-iceland", title: "Duplicate", systemImage: "icloud", assetCount: 12),
                ]),
                PhotoLibraryAlbum(id: "album-loose", title: "  ", systemImage: "photo", assetCount: 3),
            ]
        )

        #expect(catalog.smartAlbums.map(\.id) == ["smart-recents", "smart-fav"])
        #expect(catalog.smartAlbums.map(\.title) == ["Recents", "Favorites"])
        #expect(catalog.defaultAlbum?.id == "smart-recents")
        #expect(catalog.userItems.count == 2)

        let work = catalog.userItems[0]
        #expect(work.children != nil)
        #expect(work.assetCount == 17)
        #expect(work.children?.first?.title == "Untitled folder")
        #expect(work.children?.first?.assetCount == 12)
        #expect(catalog.userItems[1].title == "Untitled album")
        #expect(catalog.album(id: "album-iceland")?.title == "Iceland")
        #expect(catalog.album(id: "folder-work") == nil)

        let noSmart = PhotoLibraryCatalog(smartAlbums: [], userItems: catalog.userItems)
        #expect(noSmart.defaultAlbum?.id == "album-iceland")
    }

    @Test func authorizationStatesGateCatalogAccessAndHandleGrantAndLimited() async {
        let album = PhotoLibraryAlbum(
            id: "recents", title: "Recents", systemImage: "clock", assetCount: 2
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
        #expect(promptModel.loadedAlbum?.id == "recents")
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
            id: "trip", title: "Trip", systemImage: "photo", assetCount: 3
        )
        let second = PhotoLibraryAlbum(
            id: "favorites", title: "Favorites", systemImage: "heart", assetCount: 1
        )
        let folder = PhotoLibraryAlbum(
            folderID: "folder-1", title: "Trips", children: [first]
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
        await model.selectAlbum("trip")?.value
        #expect(model.loadedAlbum?.id == "trip")
        #expect(model.filteredAssets.map(\.id) == ["p1", "v1", "p2"])

        model.mediaFilter = .photos
        #expect(model.filteredAssets.map(\.id) == ["p1", "p2"])
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["p1", "p2"])
        #expect(model.allVisibleSelected)

        model.mediaFilter = .videos
        #expect(model.filteredAssets.map(\.id) == ["v1"])
        model.toggleSelection(for: "v1")
        #expect(model.importPayload()?.assets.map(\.id) == ["p1", "v1", "p2"])
        model.toggleSelection(for: "p1")
        #expect(model.importPayload()?.assets.map(\.id) == ["v1", "p2"])

        await model.selectAlbum("folder-1")?.value
        #expect(model.loadedAlbum?.id == "trip")
        #expect(model.selectedAssetIDs == ["v1", "p2"])

        await model.selectAlbum("favorites")?.value
        #expect(model.loadedAlbum?.id == "favorites")
        #expect(model.selectedAssetIDs.isEmpty)
        model.mediaFilter = .all
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["f1"])
        model.selectedAssetIDs.removeAll()
        #expect(model.selectedAssetIDs.isEmpty)
        model.cleanup()
        #expect(client.snapshot.stoppedCachingAllCount == 1)
    }

    @Test func browserSheetRendersStatesOffscreenWithoutTouchingRealPhotosLibrary() throws {
        let thumb = try MediaFixtures.image(width: 120, height: 90)
        let album = PhotoLibraryAlbum(
            id: "recents", title: "Recents", systemImage: "clock", assetCount: 1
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
    @Test func emptyCatalogRefreshCancelsOutstandingAlbumLoad() async {
        let album = PhotoLibraryAlbum(id: "removed", title: "Removed", systemImage: "photo", assetCount: 1)
        let asset = PhotoLibraryAsset(id: "stale", mediaType: .image, pixelWidth: 80, pixelHeight: 60)
        let started = AsyncGate(), release = AsyncGate()
        let wasCancelled = OSAllocatedUnfairLock(initialState: false)
        let client = FakePhotoLibraryClient(
            catalog: PhotoLibraryCatalog(smartAlbums: [], userItems: [album]),
            fetchHooks: ["removed": {
                await started.open()
                await release.wait()
                wasCancelled.withLock { $0 = Task.isCancelled }
                return [asset]
            }]
        )
        let model = ApplePhotosBrowserModel(client: client)
        let initialLoad = Task { await model.loadIfAuthorized() }
        await started.wait()
        client.replaceCatalog(PhotoLibraryCatalog(smartAlbums: [], userItems: []))
        await model.loadIfAuthorized()
        await release.open()
        await initialLoad.value

        #expect(wasCancelled.withLock { $0 })
        #expect(model.assets.isEmpty)
        #expect(client.snapshot.startedCachingIDs.isEmpty)
    }

    @Test func delayedOutOfOrderAlbumSwitchesKeepProvenanceBoundToLoadedAlbum() async throws {
        let directory = temporaryTestDirectory("apple-photos-album-race")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytesA = try MediaEditor.png(MediaFixtures.image(width: 64, height: 64))
        let bytesC = try MediaEditor.png(MediaFixtures.image(width: 96, height: 72))

        let albumA = PhotoLibraryAlbum(id: "A", title: "Album A", systemImage: "photo", assetCount: 1)
        let albumB = PhotoLibraryAlbum(id: "B", title: "Album B", systemImage: "photo", assetCount: 1)
        let albumC = PhotoLibraryAlbum(id: "C", title: "Album C", systemImage: "photo", assetCount: 1)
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
        #expect(model.loadedAlbum?.id == "A")
        model.selectAllVisible()
        #expect(model.importPayload()?.albumTitle == "Album A")

        let loadB = model.selectAlbum("B")
        await gateBStarted.wait()
        #expect(model.loadingAssets && model.loadedAlbum?.id == nil && model.importPayload() == nil)
        model.selectAllVisible()
        #expect(model.selectedAssetIDs.isEmpty)

        let loadC = model.selectAlbum("C")
        await gateCStarted.wait()
        await gateBRelease.open()
        await loadB?.value
        #expect(bSawCancel.withLock { $0 } && model.loadingAssets && model.loadedAlbum?.id == nil && model.assets
            .isEmpty)

        await gateCRelease.open()
        await loadC?.value
        #expect(model.loadedAlbum?.id == "C" && model.loadedAlbum?.title == "Album C")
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

    @Test func lateFetchAfterDismissalNeverRestartsThumbnailCaching() async {
        let album = PhotoLibraryAlbum(
            id: "slow", title: "Slow", systemImage: "photo", assetCount: 1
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

        #expect(model.assets.isEmpty)
        #expect(model.loadedAlbum?.id == nil)
        #expect(client.snapshot.startedCachingIDs.isEmpty)
        #expect(client.snapshot.stoppedCachingAllCount == 1)
    }
}
