import SwiftUI

/// What to do with a file Studio has just written: keep it in Photos, send it on, or find it.
struct DeliveredFileActions: View {
    let url: URL
    var addToPhotos: (URL) async throws -> Void = { try await PhotosDelivery.add($0) }

    private enum Photos: Equatable {
        case idle, adding, added, failed(String)
    }

    @State private var photos = Photos.idle

    static func isMovie(_ url: URL) -> Bool {
        ["mp4", "mov"].contains(url.pathExtension.lowercased())
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(url.lastPathComponent).fontWeight(.semibold).lineLimit(2).textSelection(.enabled)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { buttons }
                VStack(alignment: .leading, spacing: 6) { buttons }
            }
            if case let .failed(reason) = photos {
                Text(reason).font(.callout).fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: url) { photos = .idle }
    }

    @ViewBuilder private var buttons: some View {
        if Self.isMovie(url) {
            Button(photos == .added ? "Added to Photos" : photos == .adding ? "Adding to Photos…" : "Add to Photos") {
                photos = .adding
                Task {
                    do {
                        try await addToPhotos(url)
                        photos = .added
                    } catch { photos = .failed(StudioSession.describe(error)) }
                }
            }.disabled(photos == .adding || photos == .added)
        }
        ShareLink("Share…", item: url)
        Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
    }
}
