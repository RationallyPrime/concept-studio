import Foundation

/// Local media fixtures have an exact 24 fps timebase and never require a hardware encoder.
enum ProductionMovieFixture {
    static func copy(frames: Int, to destination: URL) throws {
        try copy("clip-\(frames)", ext: "mp4", to: destination)
    }

    /// Four black/white RGB bands represent the frame's binary ID, least significant digit on the left.
    static func copyNumbered(first: Int, frames: Int, to destination: URL) throws {
        try copy("numbered-\(first)-\(frames)", ext: "mov", to: destination)
    }

    private static func copy(_ name: String, ext: String, to destination: URL) throws {
        let source = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appending(path: "Fixtures/Production/\(name).\(ext)")
        try FileManager.default.copyItem(at: source, to: destination)
    }
}
