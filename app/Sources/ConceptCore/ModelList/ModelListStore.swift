import Foundation

/// Keeps the model list current without an app update. The newest list lives on main; the last good copy is kept
/// on disk, and the app carries one of its own. A request never waits for the download and never fails because
/// of it.
public struct ModelListStore: Sendable {
    /// Fixed here, so nothing in a project, a setting or the list itself can point Studio at another file.
    public static let address = URL(string:
        "https://raw.githubusercontent.com/RationallyPrime/concept-studio/main/"
            + "app/Sources/ConceptCore/Resources/ModelList.json")!
    static let sizeLimit = 512 * 1024

    let file: URL
    let transport: any HTTPTransport

    public init(
        file: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "ConceptStudio/ModelList.json"),
        transport: any HTTPTransport = URLSessionTransport()
    ) {
        self.file = file
        self.transport = transport
    }

    /// The newer of the kept copy and the app's own.
    public func current() -> ModelList {
        guard let data = try? Data(contentsOf: file), let kept = try? ModelList(data: data),
              kept.revision > ModelList.bundled.revision else { return .bundled }
        return kept
    }

    /// Fetches the list and keeps it when it is usable and newer. Anything else leaves the current one in place.
    public func refresh() async -> ModelList {
        let current = current()
        let request = URLRequest(url: Self.address, cachePolicy: .reloadIgnoringLocalCacheData)
        guard let response = try? await transport.refusingRedirects(timeout: 15).send(request),
              response.status == 200, response.body.count <= Self.sizeLimit,
              let fetched = try? ModelList(data: response.body), fetched.revision > current.revision else {
            return current
        }
        try? AtomicFile.write(response.body, to: file)
        return fetched
    }
}
