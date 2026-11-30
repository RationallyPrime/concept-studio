import AppKit
import PhotosUI
import SwiftUI

struct ApplePhotosBrowserSheet: View {
    @Bindable var session: StudioSession
    private let faceScanClient: PhotoLibraryFaceScanClient?
    @State private var model: ApplePhotosBrowserModel
    @State private var fallbackPickerItems: [PhotosPickerItem] = []
    @Environment(\.dismiss) private var dismiss

    init(
        session: StudioSession,
        client: any PhotoLibraryClient = LivePhotoLibraryClient(),
        faceScanClient: PhotoLibraryFaceScanClient? = nil
    ) {
        self.session = session
        self.faceScanClient = faceScanClient
        _model = State(initialValue: ApplePhotosBrowserModel(client: client))
    }

    private var sortedPersonReferences: [(trigger: String, url: URL)] {
        session.personReferences
            .sorted { $0.key < $1.key }
            .map { (trigger: $0.key, url: $0.value) }
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
            Divider()
            mainContent
            Divider()
            footerBar
        }
        .background(InstantPrint.ground)
        .frame(minWidth: 780, idealWidth: 880, minHeight: 540, idealHeight: 600)
        .onChange(of: fallbackPickerItems) { _, items in
            guard !items.isEmpty else { return }
            session.importPhotos(items)
            fallbackPickerItems = []
            dismiss()
        }
        .task { await model.loadIfAuthorized() }
        .onDisappear { model.cleanup() }
    }

    private var sheetHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Apple Photos").font(.title2.bold())
                    .accessibilityAddTraits(.isHeader)
                Text("Browse albums and import photos or clips directly into this project.")
                    .font(.callout).foregroundStyle(StudioStyle.supportingText)
            }
            Spacer(minLength: 8)
            if model.authorization.canBrowse {
                ViewThatFits(in: .horizontal) {
                    systemPhotosPickerButton(title: "Use system Photos picker (includes People search)")
                    systemPhotosPickerButton(title: "System picker (People search)")
                }
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 14)
    }

    @ViewBuilder private var mainContent: some View {
        switch model.authorization {
        case .notDetermined, .denied, .restricted:
            PhotoLibraryPermissionPanel(
                authorization: model.authorization,
                demoMode: session.demoMode,
                onRequestAccess: { Task { await model.requestAccess() } },
                onOpenSettings: { NSWorkspace.shared.open(ApplePhotosBrowserModel.privacyPhotosURL) },
                onCheckAgain: { Task { await model.loadIfAuthorized() } },
                fallbackPicker: {
                    systemPhotosPickerButton(title: "Use system Photos picker (includes People search)")
                }
            )
        case .authorized, .limited:
            browserSplitView
        }
    }

    private var browserSplitView: some View {
        HStack(spacing: 0) {
            albumSidebar.frame(width: 226)
            Divider()
            albumContentPane.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var albumSidebar: some View {
        let selection = Binding<String?>(
            get: { model.selectedAlbumID },
            set: { newID in
                guard let newID, newID != model.selectedAlbumID, model.catalog.album(id: newID) != nil else { return }
                model.startSelectingAlbum(newID)
            }
        )
        return List(selection: selection) {
            if !model.catalog.smartAlbums.isEmpty {
                Section("Smart Albums") {
                    ForEach(model.catalog.smartAlbums) { album in
                        PhotoLibraryAlbumRow(album: album).tag(Optional(album.id))
                    }
                }
            }
            if !model.catalog.userItems.isEmpty {
                Section("Albums") {
                    OutlineGroup(model.catalog.userItems, children: \.optionalChildren) { item in
                        if item.isFolder {
                            PhotoLibraryAlbumRow(album: item)
                        } else {
                            PhotoLibraryAlbumRow(album: item).tag(Optional(item.id))
                        }
                    }
                }
            }
        }
        .listStyle(.sidebar)
        .accessibilityLabel("Apple Photos albums")
    }

    private var albumContentPane: some View {
        VStack(alignment: .leading, spacing: 10) {
            if model.authorization == .limited {
                StudioNotice(
                    "Showing items shared under Limited Photos access. "
                        + "Use the system Photos picker to select other photos or search People."
                )
            }
            albumToolbar
            if model.matchingFaces || model.faceMatchMessage != nil {
                faceMatchBar
            }
            if let error = model.errorMessage ?? model.faceMatchError {
                StudioNotice(error, symbol: "exclamationmark.triangle")
            }
            assetGridArea
        }
        .padding(16)
    }

    private var albumToolbar: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) {
                albumTitleHeader
                Spacer(minLength: 6)
                mediaFilterPicker
                selectionButtons
                faceMatchButton
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    albumTitleHeader
                    Spacer(minLength: 6)
                    mediaFilterPicker
                }
                HStack(spacing: 8) {
                    selectionButtons
                    faceMatchButton
                }
            }
        }
    }

    private var albumTitleHeader: some View {
        HStack(spacing: 6) {
            Text(model.selectedAlbum?.title ?? "Library")
                .font(.headline).lineLimit(1)
            Text("\(model.filteredAssets.count)")
                .font(.callout).monospacedDigit().foregroundStyle(StudioStyle.supportingText)
        }
    }

    private var mediaFilterPicker: some View {
        Picker("Media type", selection: $model.mediaFilter) {
            ForEach(PhotoLibraryMediaFilter.allCases) { filter in
                Text(filter.title).tag(filter)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .frame(width: 196)
        .accessibilityLabel("Filter by media type")
    }

    @ViewBuilder private var selectionButtons: some View {
        Button(model.faceMatchOnly ? "Select all matched" : "Select all in album") {
            model.selectAllVisible()
        }
        .disabled(!model.hasCurrentLoadedAlbum || model.filteredAssets.isEmpty || model.allVisibleSelected)
        Button("Clear selection") {
            model.clearSelection()
        }
        .disabled(model.selectedAssetIDs.isEmpty)
    }

    @ViewBuilder private var faceMatchButton: some View {
        let people = sortedPersonReferences
        if people.count == 1, let person = people.first {
            Button("Match \(person.trigger) faces", systemImage: "person.crop.rectangle") {
                startFaceMatch(trigger: person.trigger, referenceURL: person.url)
            }
            .disabled(!model.hasCurrentLoadedAlbum || model.assets.isEmpty || model.matchingFaces)
            .help(
                "Score thumbnails in this album on this Mac using SFace against \(person.trigger)'s reference photo."
            )
        } else if people.count > 1 {
            Menu {
                ForEach(people, id: \.trigger) { person in
                    Button("Match \(person.trigger) faces") {
                        startFaceMatch(trigger: person.trigger, referenceURL: person.url)
                    }
                }
            } label: {
                Label("Match faces", systemImage: "person.crop.rectangle")
            }
            .disabled(!model.hasCurrentLoadedAlbum || model.assets.isEmpty || model.matchingFaces)
            .help("Score thumbnails in this album on this Mac using SFace against a saved person reference.")
        }
    }

    private var faceMatchBar: some View {
        HStack(spacing: 10) {
            if model.matchingFaces {
                ProgressView().controlSize(.small)
                Text(
                    "Matching \(model.faceMatchTrigger ?? "") faces "
                        + "(\(model.faceMatchCompleted) of \(model.faceMatchTotal))…"
                )
                .font(.callout).monospacedDigit()
                Spacer()
                Button("Cancel") { model.cancelFaceMatch(showCancelledMessage: true) }
            } else if let message = model.faceMatchMessage {
                Image(systemName: "person.crop.rectangle").foregroundStyle(InstantPrint.inkSecondary)
                Text(message).font(.callout).foregroundStyle(InstantPrint.ink)
                Spacer()
                if !model.faceMatchScores.isEmpty {
                    Toggle("Matches only", isOn: $model.faceMatchOnly).toggleStyle(.checkbox)
                }
                Button("Clear") { model.clearFaceMatch() }
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
        .background(InstantPrint.filterTrack, in: RoundedRectangle(cornerRadius: 6))
        .environment(\.colorScheme, .light)
    }

    @ViewBuilder private var assetGridArea: some View {
        if model.loadingCatalog || model.loadingAssets {
            ProgressView("Loading Apple Photos…")
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.catalog.isEmpty {
            ContentUnavailableView(
                "No photos or videos found",
                systemImage: "photo.on.rectangle",
                description: Text("Your Apple Photos library does not have any importable images or clips yet.")
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if model.filteredAssets.isEmpty {
            ContentUnavailableView(
                model.faceMatchOnly ? "No matching faces" : "Nothing in this view",
                systemImage: "photo",
                description: Text(
                    model.faceMatchOnly
                        ? "Clear the face-match filter to inspect every item in this album."
                        : "Try switching the media filter or choosing another album."
                )
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVGrid(
                    columns: [GridItem(.adaptive(minimum: 136, maximum: 170), spacing: 12, alignment: .top)],
                    alignment: .leading,
                    spacing: 12
                ) {
                    ForEach(model.filteredAssets) { asset in
                        PhotoLibraryAssetTile(
                            asset: asset,
                            selected: model.selectedAssetIDs.contains(asset.id),
                            matchScore: model.faceMatchScores[asset.id],
                            model: model
                        ) {
                            model.toggleSelection(for: asset.id)
                        }
                    }
                }
                .padding(.vertical, 2)
            }
        }
    }

    private var footerBar: some View {
        let payload = model.importPayload()
        let count = payload?.assets.count ?? 0
        return HStack(spacing: 12) {
            Button("Cancel") { dismiss() }
                .keyboardShortcut(.cancelAction)
            Spacer()
            if model.authorization.canBrowse {
                VStack(alignment: .trailing, spacing: 1) {
                    Text(count == 0 ? "Select photos or clips to import" : "\(count) selected")
                        .font(.callout.weight(.semibold)).monospacedDigit()
                    if let payload {
                        Text(PhotoImportOrigin.label(albumTitle: payload.albumTitle))
                            .font(.caption).foregroundStyle(StudioStyle.supportingText)
                    }
                }
                Button(count == 0 ? "Import selected" : "Import \(count) selected") {
                    guard let payload = model.importPayload() else { return }
                    session.importPhotoLibraryAssets(
                        payload.assets,
                        albumTitle: payload.albumTitle,
                        using: model.client
                    )
                    dismiss()
                }
                .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(payload == nil || session.busy || session.demoMode)
                .help(session.demoMode
                    ? "Close the demo to import from Apple Photos."
                    : "Import selected photos and clips (⌘↩)")
            }
        }
        .padding(.horizontal, 20).padding(.vertical, 12)
    }

    private func systemPhotosPickerButton(title: String) -> some View {
        PhotosPicker(selection: $fallbackPickerItems, matching: .any(of: [.images, .videos])) {
            Label(title, systemImage: "magnifyingglass")
        }
        .disabled(session.demoMode || session.busy)
        .help(session.demoMode
            ? "Close the demo to import from Apple Photos."
            : "Open Apple's system Photos picker, including People search and limited-access selection.")
    }

    private func startFaceMatch(trigger: String, referenceURL: URL) {
        let scanClient = faceScanClient ?? .live(session.faceRecognizer)
        model.startFaceMatch(trigger: trigger, referenceURL: referenceURL, scanClient: scanClient)
    }
}

private struct PhotoLibraryPermissionPanel<Fallback: View>: View {
    let authorization: PhotoLibraryAuthorization
    let demoMode: Bool
    let onRequestAccess: () -> Void
    let onOpenSettings: () -> Void
    let onCheckAgain: () -> Void
    @ViewBuilder let fallbackPicker: () -> Fallback

    var body: some View {
        let isNotDetermined = authorization == .notDetermined
        let isRestricted = authorization == .restricted
        VStack(spacing: 16) {
            Image(systemName: isNotDetermined ? "photo.on.rectangle.angled" : "lock.shield")
                .font(.system(size: 38)).foregroundStyle(InstantPrint.inkSecondary)
                .accessibilityHidden(true)
            Text(title(isNotDetermined: isNotDetermined, isRestricted: isRestricted))
                .font(.title3.weight(.semibold)).foregroundStyle(InstantPrint.ink)
            Text(message(isNotDetermined: isNotDetermined, isRestricted: isRestricted))
                .font(.callout).foregroundStyle(InstantPrint.inkSecondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: 480)
            HStack(spacing: 12) {
                if isNotDetermined {
                    Button("Allow Apple Photos access", action: onRequestAccess)
                        .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                        .disabled(demoMode)
                } else if !isRestricted {
                    Button("Open Privacy & Security Settings", action: onOpenSettings)
                        .buttonStyle(.borderedProminent).tint(StudioStyle.actionTint)
                    Button("Check again", action: onCheckAgain)
                }
                fallbackPicker()
            }
        }
        .padding(32)
        .background(InstantPrint.paper, in: RoundedRectangle(cornerRadius: 6))
        .shadow(color: .black.opacity(0.08), radius: 3, x: 0, y: 1.5)
        .environment(\.colorScheme, .light)
        .padding(32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func title(isNotDetermined: Bool, isRestricted: Bool) -> String {
        if isNotDetermined { return "Browse your Apple Photos albums" }
        return isRestricted ? "Apple Photos access is restricted" : "Apple Photos access is turned off"
    }

    private func message(isNotDetermined: Bool, isRestricted: Bool) -> String {
        if isNotDetermined {
            return "Allow full Photos library access to browse albums and preview thumbnails. "
                + "Face matching compares thumbnails on this Mac. Import copies the photos and clips you select "
                + "into your project."
        }
        if isRestricted {
            return "This Mac restricts direct Apple Photos library access. "
                + "You can still import photos and clips with Apple's system Photos picker."
        }
        return "Enable Photos access for ConceptStudio in Privacy & Security Settings to browse albums here, "
            + "or use Apple's system Photos picker without granting library access."
    }
}

private struct PhotoLibraryAlbumRow: View {
    let album: PhotoLibraryAlbum

    var body: some View {
        HStack(spacing: 6) {
            Label(album.title, systemImage: album.systemImage)
                .lineLimit(1).truncationMode(.tail)
            Spacer(minLength: 4)
            Text("\(album.assetCount)")
                .font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(album.title), \(album.assetCount) items")
    }
}

private struct PhotoLibraryAssetTile: View {
    let asset: PhotoLibraryAsset
    let selected: Bool
    let matchScore: Float?
    let model: ApplePhotosBrowserModel
    let onToggle: () -> Void
    @State private var thumbnail: NSImage?

    var body: some View {
        Button(action: onToggle) {
            VStack(alignment: .leading, spacing: 0) {
                thumbnailSurface
                    .frame(maxWidth: .infinity).frame(height: 116).clipped()
                    .overlay(alignment: .topLeading) { selectionBadge }
                    .overlay(alignment: .topTrailing) { mediaBadges }
                HStack(spacing: 4) {
                    Text(captionText)
                        .font(.system(size: 11)).monospacedDigit()
                        .foregroundStyle(InstantPrint.inkSecondary)
                        .lineLimit(1)
                    Spacer(minLength: 2)
                    if let matchScore {
                        Text(String(format: "%.2f", matchScore))
                            .font(.system(size: 10.5, weight: .semibold)).monospacedDigit()
                            .foregroundStyle(InstantPrint.ink)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(InstantPrint.triggerMark, in: RoundedRectangle(cornerRadius: 4))
                    }
                }
                .padding(.horizontal, 5).padding(.vertical, 5)
            }
            .padding([.horizontal, .top], 5)
            .background(InstantPrint.paper)
            .clipShape(RoundedRectangle(cornerRadius: 4))
            .shadow(color: .black.opacity(0.10), radius: 2.5, x: 0, y: 1)
            .overlay {
                if selected {
                    RoundedRectangle(cornerRadius: 4).strokeBorder(InstantPrint.developer, lineWidth: 2.5)
                }
            }
            .environment(\.colorScheme, .light)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(asset.accessibilityDescription)
        .accessibilityValue(selected ? "Selected" : "Not selected")
        .accessibilityAddTraits(selected ? [.isButton, .isSelected] : .isButton)
        .task(id: asset.id) {
            if let cached = model.cachedThumbnail(for: asset.id) {
                thumbnail = cached
            } else {
                thumbnail = await model.loadThumbnail(for: asset.id)
            }
        }
    }

    @ViewBuilder private var thumbnailSurface: some View {
        if let thumbnail {
            GeometryReader { geometry in
                let trimsHeight = geometry.size.width * thumbnail.size.height
                    > geometry.size.height * thumbnail.size.width
                Image(nsImage: thumbnail).resizable().scaledToFill()
                    .frame(
                        width: geometry.size.width, height: geometry.size.height,
                        alignment: trimsHeight ? .top : .center
                    )
            }
        } else {
            Rectangle().fill(InstantPrint.filterTrack)
                .overlay {
                    Image(systemName: asset.mediaType == .video ? "video" : "photo")
                        .foregroundStyle(InstantPrint.inkSecondary)
                }
        }
    }

    private var selectionBadge: some View {
        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(selected ? InstantPrint.developerButton : .white.opacity(0.9))
            .background(
                Circle().fill(selected ? Color.white : Color.black.opacity(0.32)).padding(2)
            )
            .padding(5)
            .accessibilityHidden(true)
    }

    private var mediaBadges: some View {
        HStack(spacing: 4) {
            if asset.isFavorite {
                Image(systemName: "heart.fill")
                    .font(.system(size: 10)).foregroundStyle(.white)
                    .padding(4).background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 4))
            }
            if let duration = asset.formattedDuration {
                HStack(spacing: 3) {
                    Image(systemName: "video.fill").font(.system(size: 9))
                    Text(duration).font(.system(size: 10, weight: .semibold)).monospacedDigit()
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 5).padding(.vertical, 3)
                .background(.black.opacity(0.6), in: RoundedRectangle(cornerRadius: 4))
            }
        }
        .padding(5)
        .accessibilityHidden(true)
    }

    private var captionText: String {
        if let date = asset.creationDate {
            return date.formatted(date: .abbreviated, time: .omitted)
        }
        return asset.dimensionsLabel
    }
}
