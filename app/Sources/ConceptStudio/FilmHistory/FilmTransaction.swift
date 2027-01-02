import ConceptCore
import Foundation

/// One save while it is being prepared. Nothing reaches the disk until all of it is ready, so a change that touches a
/// shot's plan, the scene's Blockout and its cast lands whole or not at all.
///
/// It lives on one thread, inside `FilmHistory.save`. Saves made meanwhile to the same film join it.
final class FilmTransaction: @unchecked Sendable {
    @TaskLocal static var open: FilmTransaction?

    let film: URL
    private(set) var originals: [FilmFile: Data?] = [:]
    private(set) var writes: [FilmFile: JSONValue?] = [:]

    init(film: URL) {
        self.film = film
    }

    /// What the file holds now, with anything this save has already changed. Nil when there is no file.
    func json(_ file: FilmFile) throws -> JSONValue? {
        if let written = writes[file] { return written }
        return try original(file).map(FilmFile.json(reading:))
    }

    func read<Value: Decodable>(_ type: Value.Type, from file: FilmFile) throws -> Value? {
        if let written = writes[file] { return try written?.decode(type) }
        return try original(file).map { try JSONDecoder().decode(type, from: $0) }
    }

    /// Nil takes the file away.
    func write(_ value: JSONValue?, to file: FilmFile) throws {
        _ = try original(file)
        writes[file] = .some(value)
    }

    private func original(_ file: FilmFile) throws -> Data? {
        if let known = originals[file] { return known }
        let data = try Self.data(at: file.url(in: film))
        originals[file] = .some(data)
        return data
    }

    static func data(at url: URL) throws -> Data? {
        do { return try Data(contentsOf: url) } catch let error as CocoaError
            where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile { return nil }
    }
}
