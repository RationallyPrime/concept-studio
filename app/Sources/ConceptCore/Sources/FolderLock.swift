import Foundation

/// Lets one process at a time check and write a folder's files. The window and the copy of Studio that Terminal or a
/// connected AI app starts both save the same projects, so reading a file and writing it back has to be one step.
public enum FolderLock {
    public struct Busy: LocalizedError {
        public var errorDescription: String? {
            "Another copy of ConceptStudio is still saving this project. Nothing was saved. Try again in a moment."
        }
    }

    /// The lock is on the folder itself, so it leaves no file behind and ends with the process that held it. A disk
    /// that has no locks still saves: each writer checks what is there first, lock or no lock.
    public static func hold<T>(_ folder: URL, patience: TimeInterval = 5, _ body: () throws -> T) throws -> T {
        let descriptor = open(folder.path, O_RDONLY | O_CLOEXEC)
        guard descriptor >= 0 else { return try body() }
        defer { close(descriptor) }
        let deadline = Date().addingTimeInterval(patience)
        while flock(descriptor, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK || errno == EINTR else { break }
            guard Date() < deadline else { throw Busy() }
            usleep(2000)
        }
        defer { flock(descriptor, LOCK_UN) }
        return try body()
    }
}
