import AppKit
import AVFoundation
import ConceptCore
import ImageIO
import SwiftUI

/// Downsampled photo thumbnails, decoded off the main thread and kept in a small in-memory cache.
@MainActor
enum PhotoThumbnails {
    struct Key: Hashable {
        let url: URL
        let pixels: Int
        var time: CMTime = .zero
    }

    /// Sizes snap to a few buckets so tiles, rows and detail panes share cached decodes.
    static let buckets = [128, 256, 512, 1024, 2048]
    private static var generation = 0
    private static let cache: NSCache<NSString, NSImage> = {
        let cache = NSCache<NSString, NSImage>()
        cache.countLimit = 400
        cache.totalCostLimit = 192 * 1024 * 1024
        return cache
    }()

    private static func cacheKey(_ key: Key) -> NSString {
        let time = key.time == .zero ? CMTime.zero : key.time
        return "\(key.pixels)|\(time.value)/\(time.timescale)|\(key.url.absoluteString)" as NSString
    }

    static func bucket(for length: CGFloat) -> Int {
        let wanted = Int(length.rounded(.up))
        return buckets.first { $0 >= wanted } ?? buckets[buckets.count - 1]
    }

    static func cached(_ key: Key) -> NSImage? {
        cache.object(forKey: cacheKey(key))
    }

    /// Returns the cached thumbnail or decodes one in the background. `nil` means the file is unreadable.
    static func load(_ key: Key) async -> NSImage? {
        if let image = cached(key) { return image }
        let url = key.url
        let pixels = key.pixels
        let startedGeneration = generation
        let decoded = await Task.detached(priority: .userInitiated) {
            if Sources.isVideo(Sources.suffix(of: url.lastPathComponent)) {
                return try? await MediaEditor.frame(url: url, at: key.time, pixels: pixels).image
            }
            return decode(url, maxPixels: pixels)
        }.value
        guard let decoded else { return nil }
        let image = NSImage(cgImage: decoded, size: NSSize(width: decoded.width, height: decoded.height))
        if generation == startedGeneration { store(image, for: key, cost: decoded.bytesPerRow * decoded.height) }
        return image
    }

    static func store(_ image: NSImage, for key: Key, cost: Int) {
        cache.setObject(image, forKey: cacheKey(key), cost: cost)
    }

    /// Clears every thumbnail, for example after a photo file is replaced in place.
    static func removeAll() {
        generation += 1
        cache.removeAllObjects()
    }

    nonisolated static func decode(_ url: URL, maxPixels: Int) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithURL(url as CFURL, options) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixels,
        ] as CFDictionary)
    }
}

/// A photo fitted into (or, with `fill`, cropped to cover) the space its caller gives it. Never decodes the
/// original on the main thread.
struct PhotoView: View {
    let url: URL
    var faces: [CGRect] = []
    var fill = false
    var time: CMTime = .zero
    @Environment(\.displayScale) private var displayScale
    @State private var loaded: (key: PhotoThumbnails.Key, image: NSImage?)?

    var body: some View {
        GeometryReader { geometry in
            let key = PhotoThumbnails.Key(
                url: url,
                pixels: PhotoThumbnails.bucket(for: max(geometry.size.width, geometry.size.height) * displayScale),
                time: time
            )
            content(for: key)
                .frame(width: geometry.size.width, height: geometry.size.height)
                .task(id: key) {
                    guard PhotoThumbnails.cached(key) == nil else { return }
                    let image = await PhotoThumbnails.load(key)
                    if !Task.isCancelled { loaded = (key, image) }
                }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(url.lastPathComponent)
        .accessibilityAddTraits(.isImage)
    }

    @ViewBuilder private func content(for key: PhotoThumbnails.Key) -> some View {
        if let image = PhotoThumbnails.cached(key) ?? (loaded?.key == key ? loaded?.image : nil) {
            if fill {
                // When a print trims height, it keeps the top of the photo, where people's faces are.
                GeometryReader { geometry in
                    let trimsHeight = geometry.size.width * image.size.height
                        > geometry.size.height * image.size.width
                    Image(nsImage: image).resizable().scaledToFill()
                        .frame(
                            width: geometry.size.width, height: geometry.size.height,
                            alignment: trimsHeight ? .top : .center
                        )
                }
            } else {
                Image(nsImage: image).resizable().scaledToFit()
                    .overlay { faceBoxes }
            }
        } else if loaded?.key == key {
            let movie = Sources.isVideo(Sources.suffix(of: url.lastPathComponent))
            ViewThatFits {
                ContentUnavailableView(
                    movie ? "Cannot read this clip" : "Cannot read this photo",
                    systemImage: movie ? "film" : "photo"
                )
                .frame(minWidth: 126, minHeight: 68)
                Image(systemName: movie ? "film" : "photo").foregroundStyle(.secondary)
            }
        } else {
            Rectangle().fill(StudioStyle.surface)
        }
    }

    private var faceBoxes: some View {
        GeometryReader { geometry in
            ForEach(Array(faces.enumerated()), id: \.offset) { index, face in
                RoundedRectangle(cornerRadius: 4).stroke(InstantPrint.developer, lineWidth: 2)
                    .overlay(alignment: .topLeading) {
                        Text("\(index + 1)").font(.caption.bold()).padding(.horizontal, 4).padding(.vertical, 1)
                            .foregroundStyle(.white).background(InstantPrint.developer)
                    }
                    .frame(width: face.width * geometry.size.width, height: face.height * geometry.size.height)
                    .position(x: face.midX * geometry.size.width, y: (1 - face.midY) * geometry.size.height)
            }
        }
    }
}
