import Foundation

enum PhotoLibraryMediaFilter: String, CaseIterable, Identifiable, Sendable {
    case all, photos, videos

    var id: Self {
        self
    }

    var title: String {
        switch self {
        case .all: "All"
        case .photos: "Photos"
        case .videos: "Videos"
        }
    }
}

enum PhotoLibraryMediaType: String, Equatable, Sendable {
    case image, video
}

struct PhotoLibraryAlbum: Identifiable, Hashable, Sendable {
    let id: String
    let title: String
    let systemImage: String
    let assetCount: Int
    private(set) var children: [PhotoLibraryAlbum]?

    init(id: String, title: String?, systemImage: String, assetCount: Int, fallbackTitle: String = "Untitled album") {
        self.id = id
        let trimmed = title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        self.title = trimmed.isEmpty ? fallbackTitle : trimmed
        self.systemImage = systemImage
        self.assetCount = max(0, assetCount)
    }

    init(folderID: String, title: String?, children: [Self]) {
        self.init(
            id: folderID,
            title: title,
            systemImage: "folder",
            assetCount: children.reduce(0) { $0 + $1.assetCount },
            fallbackTitle: "Untitled folder"
        )
        self.children = children
    }

    /// OutlineGroup renders an empty folder as a leaf. Selection still treats it as a folder.
    var outlineChildren: [Self]? {
        guard let children, !children.isEmpty else { return nil }
        return children
    }
}

struct PhotoLibraryCatalog: Equatable, Sendable {
    let smartAlbums: [PhotoLibraryAlbum]
    let userItems: [PhotoLibraryAlbum]

    init(smartAlbums: [PhotoLibraryAlbum], userItems: [PhotoLibraryAlbum]) {
        var seen: Set<String> = []
        self.smartAlbums = smartAlbums.filter { $0.assetCount > 0 && seen.insert($0.id).inserted }
        seen.removeAll()
        self.userItems = Self.unique(userItems, seen: &seen)
    }

    private static func unique(_ albums: [PhotoLibraryAlbum], seen: inout Set<String>) -> [PhotoLibraryAlbum] {
        albums.compactMap { album in
            guard seen.insert(album.id).inserted else { return nil }
            guard let children = album.children else { return album }
            return PhotoLibraryAlbum(folderID: album.id, title: album.title, children: unique(children, seen: &seen))
        }
    }

    var defaultAlbum: PhotoLibraryAlbum? {
        smartAlbums.first ?? firstAlbum(in: userItems)
    }

    var isEmpty: Bool {
        smartAlbums.isEmpty && userItems.isEmpty
    }

    func album(id: String) -> PhotoLibraryAlbum? {
        smartAlbums.first { $0.id == id } ?? firstAlbum(in: userItems, id: id)
    }

    private func firstAlbum(in items: [PhotoLibraryAlbum], id: String? = nil) -> PhotoLibraryAlbum? {
        for item in items {
            if let children = item.children {
                if let album = firstAlbum(in: children, id: id) { return album }
            } else if id == nil || item.id == id { return item }
        }
        return nil
    }
}

struct PhotoLibraryAsset: Identifiable, Hashable, Sendable {
    let id: String
    let mediaType: PhotoLibraryMediaType
    let pixelWidth: Int
    let pixelHeight: Int
    var creationDate: Date?
    var duration: TimeInterval = 0
    var isFavorite = false

    func matches(_ filter: PhotoLibraryMediaFilter) -> Bool {
        switch filter {
        case .all: true
        case .photos: mediaType == .image
        case .videos: mediaType == .video
        }
    }

    var formattedDuration: String? {
        guard mediaType == .video, duration.isFinite, duration > 0 else { return nil }
        let totalSeconds = Int(duration.rounded())
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    var dimensionsLabel: String {
        "\(pixelWidth) × \(pixelHeight)"
    }

    var accessibilityDescription: String {
        var parts = [mediaType == .video ? "Video clip" : "Photo"]
        if let formattedDuration { parts.append(formattedDuration) }
        if let creationDate { parts.append(creationDate.formatted(date: .abbreviated, time: .omitted)) }
        if pixelWidth > 0, pixelHeight > 0 { parts.append("\(pixelWidth) by \(pixelHeight)") }
        if isFavorite { parts.append("favorite") }
        return parts.joined(separator: ", ")
    }
}
