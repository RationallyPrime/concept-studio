import AppKit
import ConceptCore
import Foundation
import ImageIO

@MainActor @Observable
final class H3CockpitLiveFeed {
    private(set) var progress: String?
    private(set) var fraction: Double?
    private(set) var preview: NSImage?
    private(set) var previewVideo: URL?
    private(set) var previewAnimation: Animation?
    @ObservationIgnored private var socket: URLSessionWebSocketTask?
    @ObservationIgnored private var reader: Task<Void, Never>?

    struct Animation {
        let id = UUID()
        let data: Data
    }

    var hasPreview: Bool {
        preview != nil || previewVideo != nil || previewAnimation != nil
    }

    func start(server: URL, clientID: UUID, promptID: String) {
        stop()
        guard let url = Self.socketURL(server: server, clientID: clientID) else { return }
        var request = URLRequest(url: url)
        request.httpShouldHandleCookies = false
        request.setValue("ConceptStudio (ComfyUI client)", forHTTPHeaderField: "User-Agent")
        let socket = URLSession.shared.webSocketTask(with: request)
        socket.maximumMessageSize = 16 * 1024 * 1024
        self.socket = socket
        socket.resume()
        reader = Task { [weak self] in
            defer {
                socket.cancel(with: .goingAway, reason: nil)
                if self?.socket === socket {
                    self?.socket = nil
                    self?.reader = nil
                    self?.progress = nil
                    self?.fraction = nil
                }
            }
            var events = H3CockpitLiveEvents(promptID: promptID)
            do {
                try await socket.send(.string(#"{"type":"feature_flags","data":{"supports_preview_metadata":true}}"#))
                while !Task.isCancelled {
                    let message = try await socket.receive()
                    guard let self, self.socket === socket, !Task.isCancelled else { return }
                    guard let update = events.read(message) else { continue }
                    if let progress = update.progress {
                        self.progress = progress
                        fraction = update.fraction
                    }
                    if let frame = update.frame { show(frame) }
                }
            } catch {
                // The controller still watches ComfyUI history when the live socket goes away.
            }
        }
    }

    func stop(keepingPreview: Bool = false) {
        reader?.cancel()
        socket?.cancel(with: .goingAway, reason: nil)
        reader = nil
        socket = nil
        progress = nil
        fraction = nil
        if !keepingPreview { clearPreview() }
    }

    private func clearPreview() {
        if let previewVideo { try? FileManager.default.removeItem(at: previewVideo) }
        preview = nil
        previewVideo = nil
        previewAnimation = nil
    }

    private func show(_ frame: H3CockpitLiveEvents.Frame) {
        switch frame {
        case let .still(data):
            let options = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 1280,
            ] as CFDictionary
            guard let source = CGImageSourceCreateWithData(data as CFData, nil),
                  let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options) else { return }
            clearPreview()
            preview = NSImage(cgImage: image, size: .zero)
        case let .webp(data):
            clearPreview()
            previewAnimation = Animation(data: data)
        case let .mp4(data):
            let file = FileManager.default.temporaryDirectory
                .appendingPathComponent(UUID().uuidString, isDirectory: false)
                .appendingPathExtension("mp4")
            do { try data.write(to: file) } catch { return }
            clearPreview()
            previewVideo = file
        }
    }

    static func socketURL(server: URL, clientID: UUID) -> URL? {
        guard (try? CockpitComfyClient(baseURL: server)) != nil,
              var components = URLComponents(url: server.appendingPathComponent("ws"), resolvingAgainstBaseURL: false)
        else { return nil }
        components.scheme = components.scheme?.lowercased() == "https" ? "wss" : "ws"
        components.queryItems = [URLQueryItem(name: "clientId", value: clientID.uuidString)]
        return components.url
    }
}

struct H3CockpitLiveEvents {
    struct Update: Equatable {
        var progress: String?
        var fraction: Double?
        var frame: Frame?
    }

    enum Frame: Equatable, Sendable {
        case still(Data)
        case webp(Data)
        case mp4(Data)
    }

    let promptID: String
    /// Older previews and KJ frames carry no prompt ID. Their client socket must first report activity
    /// for this take. ComfyUI also sends a targeted, untagged executing event on reconnection.
    private var executing = false

    init(promptID: String) {
        self.promptID = promptID
    }

    mutating func read(_ message: URLSessionWebSocketTask.Message) -> Update? {
        switch message {
        case let .string(text): readText(text)
        case let .data(data): readBinary(data)
        @unknown default: nil
        }
    }

    private mutating func readText(_ text: String) -> Update? {
        guard let event = try? JSONValue(parsing: text).objectValue,
              let type = event["type"]?.stringValue, let data = event["data"]?.objectValue else { return nil }
        let id = data["prompt_id"]?.stringValue
        if let id, id != promptID { return nil }
        let node = data["node"]?.stringValue

        switch type {
        case "execution_start" where id == promptID:
            executing = true
            return Update(progress: "Starting on ComfyUI…")
        case "executing":
            executing = node != nil
            return node.flatMap(Self.phase).map { Update(progress: $0 + "…") }
        case "execution_success", "execution_error", "execution_interrupted":
            if id == promptID { executing = false }
            return nil
        case "progress" where id == promptID || executing:
            executing = true
            return Self.steps(value: data["value"], total: data["max"], node: node)
        case "progress_state" where id == promptID:
            let active = data["nodes"]?.objectValue?.pairs.first {
                $0.value.objectValue?["state"]?.stringValue == "running"
            }
            guard let active, let state = active.value.objectValue else { return nil }
            executing = true
            return Self.steps(value: state["value"], total: state["max"], node: active.key)
        case "kj_preview_override" where id == promptID || executing:
            return Self.kjPreview(data)
        default:
            return nil
        }
    }

    private static func kjPreview(_ data: JSONObject) -> Update? {
        var update = Self
            .steps(value: data["step"], total: data["total"], node: data["node_id"]?.stringValue) ?? Update()
        let image = data["image"]?.stringValue.flatMap { Data(base64Encoded: $0) }
        if let image, !image.isEmpty {
            switch data["mime"]?.stringValue {
            case "video/mp4": update.frame = .mp4(image)
            case "image/webp": update.frame = .webp(image)
            case nil, "image/jpeg", "image/png": update.frame = .still(image)
            default: break
            }
        }
        return update.progress == nil && update.frame == nil ? nil : update
    }

    private func readBinary(_ data: Data) -> Update? {
        guard data.count > 8 else { return nil }
        let kind = Self.networkInteger(data.prefix(4))
        let detail = Self.networkInteger(data.dropFirst(4).prefix(4))
        switch kind {
        case 1 where executing && (detail == 1 || detail == 2):
            return Update(frame: .still(Data(data.dropFirst(8))))
        case 4 where detail > 0 && detail < data.count - 8:
            let metadata = Data(data.dropFirst(8).prefix(detail))
            guard let fields = try? JSONValue(parsing: metadata).objectValue,
                  fields["prompt_id"]?.stringValue == promptID else { return nil }
            return Update(frame: .still(Data(data.dropFirst(8 + detail))))
        default:
            return nil
        }
    }

    private static func networkInteger(_ bytes: Data.SubSequence) -> Int {
        bytes.reduce(0) { ($0 << 8) | Int($1) }
    }

    private static func steps(value: JSONValue?, total: JSONValue?, node: String?) -> Update? {
        guard let value = value?.doubleValue, let total = total?.doubleValue,
              value.isFinite, total.isFinite, value >= 0, total > 0 else { return nil }
        let format = FloatingPointFormatStyle<Double>.number.precision(.fractionLength(0 ... 1))
        let step = min(value, total).formatted(format)
        return Update(
            progress: "\(phase(node) ?? "Sampling") · \(step) of \(total.formatted(format))",
            fraction: min(value, total) / total
        )
    }

    private static func phase(_ node: String?) -> String? {
        switch node {
        case "71", "190": "Generating"
        case "81", "191": "Enhancing"
        case "86": "Assembling"
        case "111": "Generating plate"
        case "127": "Writing shot prompts"
        default: nil
        }
    }
}
