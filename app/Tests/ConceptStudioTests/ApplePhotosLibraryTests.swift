import AppKit
import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import ImageIO
import os
import SwiftUI
import Testing
import UniformTypeIdentifiers

private final class FakePhotoLibraryClient: PhotoLibraryClient, Sendable {
    struct State: Sendable {
        var authorization: PhotoLibraryAuthorization
        var authorizationAfterRequest: PhotoLibraryAuthorization
        var catalog: PhotoLibraryCatalog
        var assetsByAlbum: [String: [PhotoLibraryAsset]]
        var thumbnails: [String: CGImage]
        var exports: [String: @Sendable () async throws -> PickedPhoto?]
        var fetchCatalogCount = 0
        var fetchedAlbumIDs: [String] = []
        var exportedAssetIDs: [String] = []
        var startedCachingIDs: [[String]] = []
        var stoppedCachingAllCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>

    init(
        authorization: PhotoLibraryAuthorization = .authorized,
        authorizationAfterRequest: PhotoLibraryAuthorization = .authorized,
        catalog: PhotoLibraryCatalog = PhotoLibraryCatalog(smartAlbums: [], userItems: []),
        assetsByAlbum: [String: [PhotoLibraryAsset]] = [:],
        thumbnails: [String: CGImage] = [:],
        exports: [String: @Sendable () async throws -> PickedPhoto?] = [:]
    ) {
        state = OSAllocatedUnfairLock(initialState: State(
            authorization: authorization,
            authorizationAfterRequest: authorizationAfterRequest,
            catalog: catalog,
            assetsByAlbum: assetsByAlbum,
            thumbnails: thumbnails,
            exports: exports
        ))
    }

    var snapshot: State {
        state.withLock { $0 }
    }

    func setAuthorization(_ value: PhotoLibraryAuthorization) {
        state.withLock { $0.authorization = value }
    }

    func authorizationStatus() -> PhotoLibraryAuthorization {
        state.withLock { $0.authorization }
    }

    func requestAuthorization() async -> PhotoLibraryAuthorization {
        state.withLock { current in
            current.authorization = current.authorizationAfterRequest
            return current.authorization
        }
    }

    func fetchCatalog() async throws -> PhotoLibraryCatalog {
        state.withLock { current in
            current.fetchCatalogCount += 1
            return current.catalog
        }
    }

    func fetchAssets(in albumID: String) async throws -> [PhotoLibraryAsset] {
        state.withLock { current in
            current.fetchedAlbumIDs.append(albumID)
            return current.assetsByAlbum[albumID] ?? []
        }
    }

    func thumbnail(for assetID: String, maxPixels _: Int) async -> CGImage? {
        state.withLock { $0.thumbnails[assetID] }
    }

    func exportAsset(_ asset: PhotoLibraryAsset) async throws -> PickedPhoto? {
        let loader = state.withLock { current -> (@Sendable () async throws -> PickedPhoto?)? in
            current.exportedAssetIDs.append(asset.id)
            return current.exports[asset.id]
        }
        return try await loader?()
    }

    func startCachingThumbnails(for assetIDs: [String], maxPixels _: Int) {
        state.withLock { $0.startedCachingIDs.append(assetIDs) }
    }

    func stopCachingAllThumbnails() {
        state.withLock { $0.stoppedCachingAllCount += 1 }
    }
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
        #expect(work.children.count == 2)
        #expect(work.children[0].title == "Untitled folder")
        #expect(work.children[0].assetCount == 12)
        #expect(catalog.userItems[1].title == "Untitled album")

        #expect(catalog.album(id: "album-iceland")?.title == "Iceland")
        #expect(catalog.album(id: "folder-work") == nil)
        #expect(catalog.album(id: "folder-2026") == nil)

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
        #expect(promptModel.selectedAlbumID == "recents")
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
        #expect(model.selectedAlbumID == "trip")
        #expect(model.filteredAssets.map(\.id) == ["p1", "v1", "p2"])

        model.mediaFilter = .photos
        #expect(model.filteredAssets.map(\.id) == ["p1", "p2"])
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["p1", "p2"])
        #expect(model.allVisibleSelected)

        model.mediaFilter = .videos
        #expect(model.filteredAssets.map(\.id) == ["v1"])
        #expect(!model.allVisibleSelected)
        model.toggleSelection(for: "v1")
        #expect(model.selectedAssetsInOrder.map(\.id) == ["p1", "v1", "p2"])

        model.toggleSelection(for: "p1")
        #expect(model.selectedAssetsInOrder.map(\.id) == ["v1", "p2"])

        await model.selectAlbum("folder-1")
        #expect(model.selectedAlbumID == "trip")
        #expect(model.selectedAssetIDs == ["v1", "p2"])

        await model.selectAlbum("favorites")
        #expect(model.selectedAlbumID == "favorites")
        #expect(model.selectedAssetIDs.isEmpty)
        #expect(model.assets.map(\.id) == ["f1"])

        model.mediaFilter = .all
        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["f1"])
        model.clearSelection()
        #expect(model.selectedAssetIDs.isEmpty)
        model.cleanup()
        #expect(client.snapshot.stoppedCachingAllCount == 1)
    }

    @Test func onDeviceFaceMatchScoresThumbnailsFiltersAndCleansTempFiles() async throws {
        let thumbA = try MediaFixtures.image(width: 96, height: 96)
        let thumbB = try MediaFixtures.image(width: 96, height: 96)
        let thumbC = try MediaFixtures.image(width: 96, height: 96)
        let album = PhotoLibraryAlbum(
            id: "portraits", title: "Portraits", kind: .userAlbum, systemImage: "photo", assetCount: 3
        )
        let assets = [
            PhotoLibraryAsset(id: "solo", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "group", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
            PhotoLibraryAsset(id: "other", mediaType: .image, pixelWidth: 96, pixelHeight: 96),
        ]
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            catalog: PhotoLibraryCatalog(smartAlbums: [album], userItems: []),
            assetsByAlbum: ["portraits": assets],
            thumbnails: ["solo": thumbA, "group": thumbB, "other": thumbC]
        )
        let model = ApplePhotosBrowserModel(client: client)
        await model.loadIfAuthorized()

        let seenDirs = OSAllocatedUnfairLock(initialState: Set<URL>())
        let refURL = URL(fileURLWithPath: "/tmp/ref-nora.png")
        let recognizer: PhotoLibraryFaceRecognizer = { urls, references in
            #expect(references == ["NORA7": refURL])
            var samples: [String: FaceRecognitionResult] = [:]
            for url in urls {
                seenDirs.withLock { _ = $0.insert(url.deletingLastPathComponent()) }
                #expect(FileManager.default.fileExists(atPath: url.path))
                switch url.lastPathComponent {
                case "thumb-0.jpg":
                    samples[url.lastPathComponent] = FaceRecognitionResult(faces: [
                        RecognizedFace(
                            box: .zero,
                            scores: [FaceIdentityScore(trigger: "NORA7", similarity: 0.62, band: .match)]
                        ),
                    ])
                case "thumb-1.jpg":
                    samples[url.lastPathComponent] = FaceRecognitionResult(faces: [
                        RecognizedFace(
                            box: .zero,
                            scores: [FaceIdentityScore(trigger: "NORA7", similarity: 0.14, band: .noMatch)]
                        ),
                        RecognizedFace(
                            box: .zero,
                            scores: [FaceIdentityScore(trigger: "NORA7", similarity: 0.78, band: .match)]
                        ),
                    ])
                default:
                    samples[url.lastPathComponent] = FaceRecognitionResult(faces: [
                        RecognizedFace(
                            box: .zero,
                            scores: [FaceIdentityScore(trigger: "NORA7", similarity: 0.21, band: .noMatch)]
                        ),
                    ])
                }
            }
            return FaceRecognitionBatch(samples: samples, referenceWarnings: [:])
        }

        await model.matchFaces(trigger: "NORA7", referenceURL: refURL, recognize: recognizer)
        #expect(model.faceMatchError == nil)
        #expect(model.faceMatchOnly)
        #expect(model.faceMatchScores.count == 2)
        #expect(model.filteredAssets.map(\.id) == ["group", "solo"])
        #expect(model.faceMatchMessage == "2 of 3 items matched NORA7.")

        model.selectAllVisible()
        #expect(model.selectedAssetIDs == ["group", "solo"])
        for dir in seenDirs.withLock({ $0 }) {
            #expect(!FileManager.default.fileExists(atPath: dir.path))
        }
    }

    @Test func albumBatchImportHandlesPartialFailuresHEICEXIFVideoAndProvenance() async throws {
        let directory = temporaryTestDirectory("apple-photos-album-import")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pngBytes = try MediaEditor.png(MediaFixtures.image(width: 96, height: 72))
        let heicBytes = try encodeHEICWithEXIFDate("2026:07:15 14:30:22")
        let sourceVideo = directory.appendingPathComponent("wave.mp4")
        try await MediaFixtures.video(at: sourceVideo, times: (0 ..< 9).map { Double($0) / 24 })

        let tempVideoDirBox = OSAllocatedUnfairLock<URL?>(initialState: nil)
        let assets = [
            PhotoLibraryAsset(id: "png-1", mediaType: .image, pixelWidth: 96, pixelHeight: 72),
            PhotoLibraryAsset(id: "heic-1", mediaType: .image, pixelWidth: 80, pixelHeight: 60),
            PhotoLibraryAsset(id: "video-1", mediaType: .video, pixelWidth: 64, pixelHeight: 64, duration: 0.4),
            PhotoLibraryAsset(id: "png-dup", mediaType: .image, pixelWidth: 96, pixelHeight: 72),
            PhotoLibraryAsset(id: "icloud-fail", mediaType: .image, pixelWidth: 80, pixelHeight: 60),
            PhotoLibraryAsset(id: "missing", mediaType: .image, pixelWidth: 80, pixelHeight: 60),
        ]

        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            exports: [
                "png-1": { PickedPhoto(content: .image(pngBytes), suggestedName: "portrait.png") },
                "heic-1": {
                    PickedPhoto(
                        content: .image(heicBytes),
                        suggestedName: "550e8400-e29b-41d4-a716-446655440000.heic"
                    )
                },
                "video-1": {
                    let copied = try PickedPhoto.copyVideo(from: sourceVideo)
                    if case let .video(url) = copied.content {
                        tempVideoDirBox.withLock { $0 = url.deletingLastPathComponent() }
                    }
                    return copied
                },
                "png-dup": { PickedPhoto(content: .image(pngBytes), suggestedName: "portrait.png") },
                "icloud-fail": { throw StudioError.message("iCloud download timed out.") },
                "missing": { nil },
            ]
        )

        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))

        session.demoMode = true
        session.importPhotoLibraryAssets(assets, albumTitle: "Iceland Trip", using: client)
        #expect(client.snapshot.exportedAssetIDs.isEmpty)
        session.demoMode = false

        session.importPhotoLibraryAssets(assets, albumTitle: "Iceland Trip", using: client)
        await session.task?.value
        session.stopImageAnalysis()

        #expect(session.errorMessage == nil)
        #expect(
            session.message == "3 images or clips imported. 1 was already in this project. 2 could not be imported."
        )
        let project = try #require(session.project)
        #expect(project.images.count == 3)
        #expect(project.images.contains { $0.id.hasPrefix("portrait-") && $0.id.hasSuffix(".png") })
        #expect(project.images.contains { $0.id.hasPrefix("photo-20260715-143022-") && $0.id.hasSuffix(".jpg") })
        #expect(project.images.contains { $0.id.hasPrefix("wave-") && $0.id.hasSuffix(".mp4") })

        let reopened = try await StudioProject.open(at: project.directory)
        for state in [project, reopened] {
            for image in state.images {
                #expect(state.mediaState.origins[image.id] == "Apple Photos · Iceland Trip")
            }
        }
        let tempVideoDir = try #require(tempVideoDirBox.withLock { $0 })
        #expect(!FileManager.default.fileExists(atPath: tempVideoDir.path))
    }

    @Test func albumImportPropagatesCancellationAndStopsExporting() async throws {
        let directory = temporaryTestDirectory("apple-photos-cancel")
        defer { try? FileManager.default.removeItem(at: directory) }
        let assets = [
            PhotoLibraryAsset(id: "first", mediaType: .image, pixelWidth: 80, pixelHeight: 60),
            PhotoLibraryAsset(id: "second", mediaType: .image, pixelWidth: 80, pixelHeight: 60),
        ]
        let client = FakePhotoLibraryClient(
            authorization: .authorized,
            exports: [
                "first": { throw CancellationError() },
                "second": {
                    Issue.record("Import should stop immediately on CancellationError")
                    return nil
                },
            ]
        )
        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))

        await #expect(throws: CancellationError.self) {
            _ = try await session.runPhotoImportBatch(
                assets.map { asset in { try await client.exportAsset(asset) } },
                origin: PhotoImportOrigin.label(albumTitle: "Travel")
            )
        }
        #expect(client.snapshot.exportedAssetIDs == ["first"])
    }

    @Test func browserSheetRendersStatesOffscreenWithoutTouchingRealPhotosLibrary() throws {
        let thumb = try MediaFixtures.image(width: 120, height: 90)
        let album = PhotoLibraryAlbum(
            id: "recents", title: "Recents", kind: .smartAlbum, systemImage: "clock", assetCount: 1
        )
        let asset = PhotoLibraryAsset(id: "a1", mediaType: .image, pixelWidth: 120, pixelHeight: 90)
        let session = makeTestSession(preferences: isolatedDefaults())
        let states: [PhotoLibraryAuthorization] = [.notDetermined, .denied, .authorized]

        for auth in states {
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

    private func encodeHEICWithEXIFDate(_ dateString: String) throws -> Data {
        let image = try MediaFixtures.image(width: 80, height: 60)
        let output = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(output, UTType.heic.identifier as CFString, 1, nil)
        )
        let properties: [CFString: Any] = [
            kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: dateString],
        ]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ApplePhotosLibraryTests.\(UUID())")!
    }
}
