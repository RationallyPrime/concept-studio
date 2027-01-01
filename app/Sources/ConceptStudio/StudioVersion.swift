import Foundation

enum StudioVersion {
    static let marketing: String = {
        if let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String,
           Bundle.main.bundleIdentifier == "is.conceptstudio.app" { return version }
        guard let url = Bundle.module.url(forResource: "Version", withExtension: "txt"),
              let value = try? String(contentsOf: url, encoding: .utf8) else { return "" }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }()
}
