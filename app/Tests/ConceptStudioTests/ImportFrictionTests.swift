import ConceptCore
@testable import ConceptStudio
import CoreGraphics
import Foundation
import os
import Testing

final class FakePhotoLibraryClient: PhotoLibraryClient, Sendable {
    struct State: Sendable {
        var authorization: PhotoLibraryAuthorization
        var authorizationAfterRequest: PhotoLibraryAuthorization
        var catalog: PhotoLibraryCatalog
        var assetsByAlbum: [String: [PhotoLibraryAsset]]
        var fetchHooks: [String: @Sendable () async throws -> [PhotoLibraryAsset]]
        var thumbnails: [String: CGImage]
        var exports: [String: @Sendable () async throws -> PickedPhoto?]
        var fetchCatalogCount = 0
        var fetchedAlbumIDs: [String] = []
        var exportedAssetIDs: [String] = []
        var startedCachingIDs: [[String]] = []
        var stoppedCachingAllCount = 0
    }

    private let state: OSAllocatedUnfairLock<State>
    private let thumbnailHook: (@Sendable (String) async -> CGImage?)?

    init(
        authorization: PhotoLibraryAuthorization = .authorized,
        authorizationAfterRequest: PhotoLibraryAuthorization = .authorized,
        catalog: PhotoLibraryCatalog = PhotoLibraryCatalog(smartAlbums: [], userItems: []),
        assetsByAlbum: [String: [PhotoLibraryAsset]] = [:],
        fetchHooks: [String: @Sendable () async throws -> [PhotoLibraryAsset]] = [:],
        thumbnails: [String: CGImage] = [:],
        thumbnailHook: (@Sendable (String) async -> CGImage?)? = nil,
        exports: [String: @Sendable () async throws -> PickedPhoto?] = [:]
    ) {
        self.thumbnailHook = thumbnailHook
        state = OSAllocatedUnfairLock(initialState: State(
            authorization: authorization,
            authorizationAfterRequest: authorizationAfterRequest,
            catalog: catalog,
            assetsByAlbum: assetsByAlbum,
            fetchHooks: fetchHooks,
            thumbnails: thumbnails,
            exports: exports
        ))
    }

    var snapshot: State {
        state.withLock { $0 }
    }

    func replaceCatalog(_ catalog: PhotoLibraryCatalog) {
        state.withLock { $0.catalog = catalog }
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
        let (hook, fallback): ((@Sendable () async throws -> [PhotoLibraryAsset])?, [PhotoLibraryAsset]) =
            state.withLock { current in
                current.fetchedAlbumIDs.append(albumID)
                return (current.fetchHooks[albumID], current.assetsByAlbum[albumID] ?? [])
            }
        if let hook { return try await hook() }
        return fallback
    }

    func thumbnail(for assetID: String, maxPixels _: Int) async -> CGImage? {
        if let thumbnailHook { return await thumbnailHook(assetID) }
        return state.withLock { $0.thumbnails[assetID] }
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

@Suite("Project import friction")
@MainActor
struct ImportFrictionTests {
    @Test func nestedFolderImportsAllMediaAndTheirOwnCaptions() async throws {
        let directory = temporaryTestDirectory("recursive-import")
        defer { try? FileManager.default.removeItem(at: directory) }
        let input = directory.appendingPathComponent("input")
        let nested = input.appendingPathComponent("people/portraits")
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        let bytes = try MediaEditor.png(MediaFixtures.image())
        try bytes.write(to: input.appendingPathComponent("same.png"))
        try bytes.write(to: nested.appendingPathComponent("same.png"))
        try Data("top-level caption".utf8).write(to: input.appendingPathComponent("same.txt"))
        try Data("nested caption".utf8).write(to: nested.appendingPathComponent("same.txt"))
        let files = try MediaEditor.importableFiles(in: input)
        #expect(files.count == 2)
        var project = try StudioProject.create(at: directory.appendingPathComponent("project"))
        try await project.importFiles(files)
        #expect(Set(project.images.map(\.id)) == ["same.png", "same-2.png"])
        #expect(Set(project.images.map(\.caption)) == ["top-level caption", "nested caption"])
    }

    @Test func newProjectRefusesExistingNonprojectBeforeClosingCurrentProject() async throws {
        let directory = temporaryTestDirectory("new-project-collision")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = makeTestSession(preferences: isolatedDefaults())
        let original = try StudioProject.create(at: directory.appendingPathComponent("original"))
        session.project = original
        let target = directory.appendingPathComponent("occupied")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("keep me".utf8).write(to: target.appendingPathComponent("notes.txt"))
        session.createProject(at: target)
        await session.task?.value
        #expect(session.project?.directory == original.directory)
        #expect(session.errorMessage?.contains("already exists") == true)
        #expect(!FileManager.default.fileExists(atPath: target.appendingPathComponent("images").path))
    }

    @Test func newProjectOpensExistingProject() async throws {
        let directory = temporaryTestDirectory("new-existing-project")
        defer { try? FileManager.default.removeItem(at: directory) }
        let preferences = isolatedDefaults()
        let session = makeTestSession(preferences: preferences)
        var project = try StudioProject.create(at: directory.appendingPathComponent("named project"))
        _ = try project.importData(MediaEditor.png(MediaFixtures.image()), name: "kept.png")
        session.createProject(at: project.directory)
        await session.task?.value
        session.stopImageAnalysis()
        #expect(session.project?.images.map(\.id) == ["kept.png"])
    }

    @Test func exactDuplicatesAreGroupedAndHighestResolutionIsKeptByDefault() async throws {
        let directory = temporaryTestDirectory("duplicate-bytes")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try MediaEditor.png(MediaFixtures.image(width: 640, height: 512))
        let first = directory.appendingPathComponent("a.png")
        let second = directory.appendingPathComponent("b.png")
        try bytes.write(to: first)
        try bytes.write(to: second)
        let analyses = try await VisionInspector().analyze([first, second])
        #expect(analyses["b.png"]?.duplicateOf == "a.png")
        #expect(analyses["b.png"]?.warnings.contains { $0.contains("Exact duplicate") } == true)
        let groups = DuplicateCuration.groups(
            images: [ProjectImage(url: first), ProjectImage(url: second)],
            analyses: analyses
        )
        #expect(groups.count == 1)
        #expect(DuplicateCuration.recommendedExclusions(groups: groups, analyses: analyses) == ["b.png"])
        var larger = analyses
        larger["b.png"]?.width = 1280
        larger["b.png"]?.height = 1024
        #expect(DuplicateCuration.recommendedExclusions(groups: groups, analyses: larger) == ["a.png"])
    }

    @Test func photosImportBatchContinuesPastFailuresAndReportsProgressAndCounts() async throws {
        let directory = temporaryTestDirectory("photos-batch-resilience")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let unsupported = directory.appendingPathComponent("clip.mkv")
        try Data("not a supported movie".utf8).write(to: unsupported)
        let firstBytes = try MediaEditor.png(MediaFixtures.image(width: 80, height: 60))
        let secondBytes = try MediaEditor.png(MediaFixtures.image(width: 96, height: 64))
        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))

        var progressMessages: [String] = []
        let loaders: [@MainActor () async throws -> PickedPhoto?] = [
            {
                progressMessages.append(session.message)
                return PickedPhoto(content: .image(firstBytes), suggestedName: "portrait-one.png")
            },
            {
                progressMessages.append(session.message)
                return nil
            },
            {
                progressMessages.append(session.message)
                return try PickedPhoto.copyVideo(from: unsupported)
            },
            {
                progressMessages.append(session.message)
                return PickedPhoto(content: .image(firstBytes), suggestedName: "portrait-one.png")
            },
            {
                progressMessages.append(session.message)
                return PickedPhoto(content: .image(Data("corrupt".utf8)), suggestedName: "broken.png")
            },
            {
                progressMessages.append(session.message)
                return PickedPhoto(content: .image(secondBytes), suggestedName: "portrait-two.png")
            },
        ]

        session.importPhotoLoaders(loaders)
        await session.task?.value
        session.stopImageAnalysis()

        #expect(progressMessages == [
            "Importing 1 of 6 from Apple Photos…",
            "Importing 2 of 6 from Apple Photos…",
            "Importing 3 of 6 from Apple Photos…",
            "Importing 4 of 6 from Apple Photos…",
            "Importing 5 of 6 from Apple Photos…",
            "Importing 6 of 6 from Apple Photos…",
        ])
        #expect(session.project?.images.count == 2)
        #expect(session.errorMessage == nil)
        #expect(
            session.message == "2 images or clips imported. 1 was already in this project. 3 could not be imported."
        )
        #expect(PhotoImportSummary(added: 12, already: 1, skipped: 2).message
            == "12 images or clips imported. 1 was already in this project. 2 could not be imported.")
        #expect(PhotoImportSummary(added: 1, already: 0, skipped: 0).message == "1 image or clip imported.")
    }

    @Test func photosImportBatchPropagatesCancellation() async throws {
        let directory = temporaryTestDirectory("photos-batch-cancel")
        defer { try? FileManager.default.removeItem(at: directory) }
        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))

        await #expect(throws: CancellationError.self) {
            _ = try await session.runPhotoImportBatch([
                { throw CancellationError() },
            ])
        }
    }

    @Test func droppedMixedFoldersAndFilesImportInOneBatchAndSkipUnsupported() async throws {
        let directory = temporaryTestDirectory("dropped-mixed-batch")
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("folder/nested")
        let loose = directory.appendingPathComponent("loose")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: loose, withIntermediateDirectories: true)

        let bytes = try MediaEditor.png(MediaFixtures.image())
        let nestedImage = folder.appendingPathComponent("nested.png")
        try bytes.write(to: nestedImage)
        try Data("nested caption".utf8).write(to: folder.appendingPathComponent("nested.txt"))
        let looseImage = loose.appendingPathComponent("solo.png")
        try bytes.write(to: looseImage)
        let pdf = loose.appendingPathComponent("notes.pdf")
        try Data("pdf".utf8).write(to: pdf)

        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))
        session.importDroppedMedia([
            directory.appendingPathComponent("folder"),
            nestedImage,
            looseImage,
            pdf,
        ])

        await session.task?.value
        session.stopImageAnalysis()
        let project = try #require(session.project)
        #expect(session.errorMessage == nil)
        #expect(session.message == "Imported 2 images or clips. 1 unsupported item was ignored.")
        #expect(Set(project.images.map(\.id)) == ["nested.png", "solo.png"])
        #expect(project.images.first(where: { $0.id == "nested.png" })?.caption == "nested caption")
    }

    @Test(arguments: [false, true])
    func finderImportPreservesConcurrentCaptionSave(final: Bool) async throws {
        let folder = temporaryTestDirectory("drop-while-editing")
        defer { try? FileManager.default.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input")
        try FileManager.default.createDirectory(at: input, withIntermediateDirectories: true)
        let bytes = try MediaEditor.png(MediaFixtures.image(width: 80, height: 60))
        for index in 0 ..< 40 {
            let name = String(format: "%02d", index)
            try bytes.write(to: input.appendingPathComponent(name + ".png"))
            try Data("companion".utf8).write(to: input.appendingPathComponent(name + ".txt"))
        }
        let session = makeTestSession(preferences: isolatedDefaults())
        var project = try StudioProject.create(at: folder.appendingPathComponent("project"))
        let id = try project.importData(bytes, name: "existing.png")
        session.project = project
        session.saveCaption(id: id, text: "Earlier caption.", final: !final)
        await session.editTask?.value

        session.importDroppedMedia([input])
        let firstImport = project.imagesDirectory.appendingPathComponent("00.png")
        while session.busy, !FileManager.default.fileExists(atPath: firstImport.path) {
            await Task.yield()
        }
        try #require(session.busy)
        session.saveCaption(id: id, text: "Saved during Finder import.", final: final)
        await session.editTask?.value
        await session.task?.value
        session.stopImageAnalysis()

        let live = try #require(session.project)
        let reopened = try await StudioProject.open(at: project.directory)
        for result in [live, reopened] {
            let edited = try #require(result.images.first { $0.id == id })
            #expect(edited.caption == "Saved during Finder import.")
            #expect(edited.isFinal == final)
            #expect(result.mediaState.editedCaptions.contains(id) == !final)
            #expect(result.images.count == 41)
        }
    }

    @Test(arguments: [false, true])
    func photosDestinationFailurePreservesOnlyCompletedItems(blockMediaState: Bool) async throws {
        let folder = temporaryTestDirectory("photos-write-failure")
        defer { try? FileManager.default.removeItem(at: folder) }
        let session = makeTestSession(preferences: isolatedDefaults())
        let project = try StudioProject.create(at: folder.appendingPathComponent("project"))
        session.project = project
        let bytes = try MediaEditor.png(MediaFixtures.image(width: 64, height: 48))
        let failedName = PhotoImportName.make(
            suggested: "failed.png", captured: nil, hash: VisionInspector.contentHash(bytes), suffix: "png"
        )
        let existingSidecar = project.imagesDirectory.appendingPathComponent(failedName)
            .deletingPathExtension().appendingPathExtension("txt")
        let existingContents = Data("Keep this sidecar".utf8)
        try existingContents.write(to: existingSidecar)
        let metadata = blockMediaState ? ProjectMediaState.url(in: project.directory) : project.jobURL
        let held = folder.appendingPathComponent("held")
        session.importPhotoLoaders([
            { PickedPhoto(content: .image(bytes), suggestedName: "kept.png") },
            {
                try FileManager.default.moveItem(at: metadata, to: held)
                try FileManager.default.createDirectory(at: metadata, withIntermediateDirectories: false)
                try Data().write(to: metadata.appendingPathComponent("occupied"))
                return PickedPhoto(content: .image(bytes), suggestedName: "failed.png")
            },
            {
                Issue.record("Photos should stop when its destination cannot be written")
                return nil
            },
        ])
        await session.task?.value
        session.stopImageAnalysis()
        #expect(session.errorMessage?.contains("1 image or clip imported. Could not save") == true)
        #expect(try Data(contentsOf: existingSidecar) == existingContents)
        try FileManager.default.removeItem(at: metadata)
        try FileManager.default.moveItem(at: held, to: metadata)
        let live = try #require(session.project)
        let reopened = try await StudioProject.open(at: project.directory)
        for result in [live, reopened] {
            #expect(result.images.count == 1)
            let kept = try #require(result.images.first)
            #expect(kept.id.hasPrefix("kept-"))
            #expect(result.mediaState.origins == [kept.id: "Apple Photos"])
            #expect(Set(result.job.samples.keys) == [kept.id])
        }
    }

    @Test func referenceDropPicksFirstRegularImageURL() throws {
        let directory = temporaryTestDirectory("reference-drop-filter")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let folder = directory.appendingPathComponent("sub")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let textFile = directory.appendingPathComponent("notes.txt")
        let videoFile = directory.appendingPathComponent("clip.mp4")
        let imageFile = directory.appendingPathComponent("ref.png")
        try Data("x".utf8).write(to: textFile)
        try Data("x".utf8).write(to: videoFile)
        try MediaEditor.png(MediaFixtures.image()).write(to: imageFile)

        let webURL = try #require(URL(string: "https://example.com/ref.png"))
        let chosen = ConceptsView.firstDroppedImageURL(in: [webURL, folder, textFile, videoFile, imageFile])
        #expect(chosen == imageFile)
        #expect(ConceptsView.firstDroppedImageURL(in: [webURL, folder, textFile, videoFile]) == nil)
    }

    @Test func photosImportBatchRecordsCustomAlbumOriginProvenance() async throws {
        let directory = temporaryTestDirectory("photos-album-origin")
        defer { try? FileManager.default.removeItem(at: directory) }
        let bytes = try MediaEditor.png(MediaFixtures.image(width: 80, height: 60))
        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: directory.appendingPathComponent("project"))

        session.importPhotoLoaders(
            [{ PickedPhoto(content: .image(bytes), suggestedName: "studio-shot.png") }],
            origin: PhotoImportOrigin.label(albumTitle: "Portraits")
        )
        await session.task?.value
        session.stopImageAnalysis()

        let project = try #require(session.project)
        let imported = try #require(project.images.first)
        #expect(project.mediaState.origins[imported.id] == "Apple Photos · Portraits")
        let reopened = try await StudioProject.open(at: project.directory)
        #expect(reopened.mediaState.origins[imported.id] == "Apple Photos · Portraits")
        #expect(PhotoImportOrigin.label(albumTitle: "   ") == "Apple Photos")
        #expect(PhotoImportOrigin.label(albumTitle: nil) == "Apple Photos")
    }

    private func isolatedDefaults() -> UserDefaults {
        UserDefaults(suiteName: "ImportFrictionTests.\(UUID())")!
    }
}

extension ImportFrictionTests {
    @Test func albumBatchImportHandlesPartialFailuresHEICEXIFVideoAndProvenance() async throws {
        let directory = temporaryTestDirectory("apple-photos-album-import")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }

        let pngBytes = try MediaEditor.png(MediaFixtures.image(width: 96, height: 72))
        let heicBytes = try Data(contentsOf: MediaFixtures.datedHEIC)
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
        #expect(project.images.contains { $0.id.hasPrefix("photo-20260715-143022-") && $0.id.hasSuffix(".png") })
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

    @Test func sameRotatedHEICFromPhotosAndDiskHasOneUprightTrainingImage() async throws {
        let root = temporaryTestDirectory("two-doors")
        defer { try? FileManager.default.removeItem(at: root) }
        let original = try Data(contentsOf: MediaFixtures.rotatedHEIC)
        var disk = try StudioProject.create(at: root.appendingPathComponent("Disk"))
        try await disk.importFiles([MediaFixtures.rotatedHEIC])
        let diskFile = try #require(disk.images.first?.url)

        let session = makeTestSession(preferences: isolatedDefaults())
        session.project = try StudioProject.create(at: root.appendingPathComponent("Library"))
        let photo = PickedPhoto(content: .image(original), suggestedName: nil)
        let summary = try await session.runPhotoImportBatch([{ photo }, { photo }])
        #expect(summary.added == 1 && summary.already == 1)
        let file = try #require(session.project?.images.first?.url)
        #expect(file.pathExtension == "png")
        let bytes = try Data(contentsOf: file)
        let fromDisk = try Data(contentsOf: diskFile)
        #expect(bytes == fromDisk)
        let upright = try MediaEditor.orientedImage(bytes)
        #expect(upright.width == 1350 && upright.height == 1800)
        #expect(try Data(contentsOf: MediaFixtures.rotatedHEIC) == original)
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
}
