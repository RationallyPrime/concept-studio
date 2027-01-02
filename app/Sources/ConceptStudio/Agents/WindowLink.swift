import Darwin
import Foundation

/// How `ConceptStudio mcp`, a separate copy of the app, asks the open window for something.
///
/// It is a local socket: a file in the app's own sandbox container that only this user can open. Nothing listens on
/// the network. Each side also checks that the other is this same app before it reads or sends a word. One connection
/// carries one request and its answer.
enum WindowLink {
    enum Failure: LocalizedError {
        case closed, otherVersion, noAnswer, cutOff
        case unavailable(String)

        var errorDescription: String? {
            switch self {
            case .closed:
                "ConceptStudio isn’t open. Ask the director to open it, with this film, and try again."
            case .otherVersion:
                "This connector and the open ConceptStudio are not the same version. Ask the director to quit and "
                    + "reopen ConceptStudio, then restart its connection in your app."
            case .noAnswer:
                "ConceptStudio is busy and did not answer. Ask the director to finish what is on its screen. "
                    + "Check what was done before you ask again."
            case .cutOff:
                "ConceptStudio closed before it answered. Ask the director to open it again, and check what was done "
                    + "before you repeat the request."
            case let .unavailable(reason): "ConceptStudio could not be reached. " + reason
            }
        }
    }

    /// A socket's path may have 103 bytes, so it stays near the top of the container.
    static var standardPath: String {
        ProcessInfo.processInfo.environment["APP_SANDBOX_CONTAINER_ID"] == nil
            ? NSTemporaryDirectory() + "is.conceptstudio.link" : NSHomeDirectory() + "/.studio-link"
    }

    /// Sends one request to the window and waits for its answer.
    static func ask(_ request: Data, at path: String, patience: TimeInterval = 20) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global().async {
                continuation.resume(with: Result { try askNow(request, at: path, patience: patience) })
            }
        }
    }

    private static func askNow(_ request: Data, at path: String, patience: TimeInterval) throws -> Data {
        let connection = try LinkSocket()
        guard try connection.reach(path) else { throw Failure.closed }
        guard LinkIdentity.isThisApp(connection) else { throw Failure.otherVersion }
        connection.setPatience(patience)
        guard connection.send(request) else { throw Failure.cutOff }
        switch connection.receive() {
        case let .message(answer): return answer
        case .tooSlow: throw Failure.noAnswer
        case .ended: throw Failure.cutOff
        }
    }
}

/// The open window's end of the link.
extension WindowLink {
    /// Answers connectors until Studio quits. The caller must already hold the budget ledger, which only one copy of
    /// Studio can. What is at `path` was then left by a copy that is gone.
    static func listen(at path: String, answer: @escaping @MainActor (Data) async -> Data) throws {
        let socket = try LinkSocket()
        unlink(path)
        try socket.listen(at: path)
        let thread = Thread {
            while let caller = socket.accept() {
                DispatchQueue.global().async { serve(caller, answer) }
            }
        }
        thread.name = "AI app connector"
        thread.start()
    }

    private static func serve(_ caller: LinkSocket, _ answer: @escaping @MainActor (Data) async -> Data) {
        caller.setPatience(10)
        guard LinkIdentity.isThisApp(caller), case let .message(request) = caller.receive() else { return }
        Task { @MainActor in
            // It gave up while the window was busy. Nobody would hear that the request went through.
            guard caller.isOpen else { return }
            let reply = await answer(request)
            DispatchQueue.global().async { _ = caller.send(reply) }
        }
    }
}

/// A Unix socket whose messages each start with their length.
final class LinkSocket: Sendable {
    enum Received {
        case message(Data), tooSlow, ended
    }

    /// Requests and answers are short text.
    private static let longest: UInt32 = 4 << 20
    let file: Int32

    init() throws {
        file = socket(AF_UNIX, SOCK_STREAM, 0)
        guard file >= 0 else { throw Self.failure }
        prepare()
    }

    private init(accepted: Int32) {
        file = accepted
        prepare()
    }

    deinit { close(file) }

    private static var failure: WindowLink.Failure {
        .unavailable(String(cString: strerror(errno)))
    }

    private func prepare() {
        var on: Int32 = 1
        // A caller that leaves must not end the app with a signal.
        setsockopt(file, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        _ = fcntl(file, F_SETFD, FD_CLOEXEC)
    }

    func setPatience(_ seconds: TimeInterval) {
        var time = timeval(tv_sec: Int(seconds), tv_usec: Int32((seconds - seconds.rounded(.down)) * 1_000_000))
        for option in [SO_RCVTIMEO, SO_SNDTIMEO] {
            setsockopt(file, SOL_SOCKET, option, &time, socklen_t(MemoryLayout<timeval>.size))
        }
    }

    func listen(at path: String) throws {
        guard try withAddress(path, { bind(file, $0, $1) }) == 0, chmod(path, 0o600) == 0,
              Darwin.listen(file, 16) == 0 else { throw Self.failure }
    }

    /// False when no window is listening.
    func reach(_ path: String) throws -> Bool {
        if try withAddress(path, { connect(file, $0, $1) }) == 0 { return true }
        guard errno == ENOENT || errno == ECONNREFUSED else { throw Self.failure }
        return false
    }

    func accept() -> LinkSocket? {
        while true {
            let caller = Darwin.accept(file, nil, nil)
            if caller >= 0 { return LinkSocket(accepted: caller) }
            switch errno {
            case EINTR, ECONNABORTED: continue
            // Out of files for now: wait for some to close.
            case EMFILE, ENFILE: sleep(1)
            default: return nil
            }
        }
    }

    var isOpen: Bool {
        var byte: UInt8 = 0
        let count = recv(file, &byte, 1, MSG_PEEK | MSG_DONTWAIT)
        return count > 0 || (count < 0 && (errno == EAGAIN || errno == EWOULDBLOCK))
    }

    func send(_ message: Data) -> Bool {
        var size = UInt32(message.count).bigEndian
        var bytes = withUnsafeBytes(of: &size) { Data($0) } + message
        while !bytes.isEmpty {
            let count = bytes.withUnsafeBytes { write(file, $0.baseAddress, $0.count) }
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { return false }
            bytes = Data(bytes.dropFirst(count))
        }
        return true
    }

    func receive() -> Received {
        switch read(4) {
        case let .message(header):
            let size = header.reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
            return size <= Self.longest ? read(Int(size)) : .ended
        case let other: return other
        }
    }

    private func read(_ size: Int) -> Received {
        var bytes = Data()
        var buffer = [UInt8](repeating: 0, count: min(size, 64 << 10))
        while bytes.count < size {
            let count = Darwin.read(file, &buffer, min(buffer.count, size - bytes.count))
            if count < 0, errno == EINTR { continue }
            if count < 0, errno == EAGAIN { return .tooSlow }
            guard count > 0 else { return .ended }
            bytes.append(contentsOf: buffer.prefix(count))
        }
        return .message(bytes)
    }

    private func withAddress(
        _ path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) -> Int32
    ) throws -> Int32 {
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
            throw WindowLink.Failure.unavailable("The path to its folder is too long.")
        }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        return withUnsafePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }
}
