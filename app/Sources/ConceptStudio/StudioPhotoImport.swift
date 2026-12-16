import ConceptCore
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

struct PhotoImportSummary: Equatable, Sendable {
    var added = 0
    var already = 0
    var skipped = 0

    var message: String {
        let imported = added == 1 ? "1 image or clip imported." : "\(added) images or clips imported."
        var parts = [imported]
        if already > 0 {
            parts.append(already == 1 ? "1 was already in this project." : "\(already) were already in this project.")
        }
        if skipped > 0 {
            parts.append(skipped == 1 ? "1 could not be imported." : "\(skipped) could not be imported.")
        }
        return parts.joined(separator: " ")
    }
}

enum PhotoImportOrigin {
    static func label(albumTitle: String?) -> String {
        guard let trimmed = albumTitle?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return "Apple Photos"
        }
        return "Apple Photos · \(trimmed)"
    }
}

/// PhotosPicker deletes its received video URL once the FileRepresentation closure returns,
/// so the video is copied into a temporary directory owned by this instance until deinit.
final class PickedPhoto: Transferable, Sendable {
    let content: ImportContent
    let suggestedName: String?
    let fallbackCaptureDate: Date?

    init(content: ImportContent, suggestedName: String?, fallbackCaptureDate: Date? = nil) {
        self.content = content
        self.suggestedName = suggestedName
        self.fallbackCaptureDate = fallbackCaptureDate
    }

    deinit {
        if case let .video(file) = content {
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }
    }

    func prepareForImport() async throws -> (name: String, content: ImportContent) {
        switch content {
        case let .image(bytes):
            let captured = PhotoImportName.captureDate(bytes)
            let (data, suffix) = try PhotoImportName.readable(bytes)
            let name = PhotoImportName.make(
                suggested: suggestedName,
                captured: captured ?? PhotoImportName.captureDate(data) ?? fallbackCaptureDate,
                hash: VisionInspector.contentHash(data),
                suffix: suffix
            )
            return (name, .image(data))
        case let .video(file):
            let hash = try await VisionInspector.contentHash(fileURL: file)
            let name = PhotoImportName.make(
                suggested: suggestedName,
                captured: fallbackCaptureDate,
                hash: hash,
                suffix: file.pathExtension.lowercased()
            )
            return (name, .video(file))
        }
    }

    /// The transfer owns the directory as soon as it exists, including while Photos is still filling the file.
    static func videoDestination(
        named filename: String, captured: Date? = nil
    ) throws -> (file: URL, photo: PickedPhoto) {
        guard Sources.isVideo(Sources.suffix(of: filename)) else {
            throw StudioError.message("This clip format is not supported. Export an MP4 or MOV file from Photos.")
        }
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ConceptStudio-Photos-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let target = directory.appendingPathComponent(URL(fileURLWithPath: filename).lastPathComponent)
        return (target, PickedPhoto(content: .video(target), suggestedName: filename, fallbackCaptureDate: captured))
    }

    static func copyVideo(from source: URL) throws -> PickedPhoto {
        let destination = try videoDestination(named: source.lastPathComponent)
        try FileManager.default.copyItem(at: source, to: destination.file)
        return destination.photo
    }

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            try PickedPhoto.copyVideo(from: received.file)
        }
        FileRepresentation(importedContentType: .image) { received in
            try PickedPhoto(
                content: .image(Data(contentsOf: received.file)), suggestedName: received.file.lastPathComponent
            )
        }
        DataRepresentation(importedContentType: .image) { data in
            PickedPhoto(content: .image(data), suggestedName: nil)
        }
    }
}

enum PhotoImportName {
    static func make(suggested: String?, captured: Date?, hash: String, suffix: String) -> String {
        let stem: String = if let readable = suggested.flatMap(readableStem) {
            readable
        } else if let captured {
            (Sources.isVideo("." + suffix) ? "clip-" : "photo-") + dateStem(captured)
        } else {
            Sources.isVideo("." + suffix) ? "clip" : "photo"
        }
        return "\(stem)-\(hash.prefix(8)).\(suffix)"
    }

    static func readable(_ data: Data) throws -> (Data, String) {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source).map({ UTType($0 as String) }) ?? nil else {
            throw StudioError.message("This photo could not be read. Export it from Photos and import the file.")
        }
        if let suffix = type.preferredFilenameExtension?.lowercased(),
           Sources.imageSuffixes.contains("." + suffix) {
            return (data, suffix == "jpeg" ? "jpg" : suffix)
        }
        if type == .heic || type == .heif {
            return try (MediaEditor.orientedPNG(data), "png")
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, UTType.jpeg.identifier as CFString, 1, nil)
        else { throw StudioError.message("This photo could not be converted to JPEG.") }
        CGImageDestinationAddImageFromSource(
            destination, source, 0, [kCGImageDestinationLossyCompressionQuality: 0.92] as CFDictionary
        )
        guard CGImageDestinationFinalize(destination) else {
            throw StudioError.message("This photo could not be converted to JPEG.")
        }
        return (output as Data, "jpg")
    }

    static func captureDate(_ data: Data) -> Date? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any]
        else { return nil }
        let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        guard let text = exif?[kCGImagePropertyExifDateTimeOriginal] as? String
            ?? tiff?[kCGImagePropertyTIFFDateTime] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyy:MM:dd HH:mm:ss"
        return formatter.date(from: text)
    }

    static func dateStem(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(identifier: "UTC")
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        return formatter.string(from: date)
    }

    static func readableStem(_ name: String) -> String? {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let cleaned = String(stem.unicodeScalars.map { allowed.contains($0) ? Character($0) : "-" })
            .split(separator: "-", omittingEmptySubsequences: true).joined(separator: "-")
        guard !cleaned.isEmpty, UUID(uuidString: cleaned) == nil else { return nil }
        return String(cleaned.prefix(60))
    }
}
