import Foundation

struct ReferenceAssetBuildProgress: Equatable, Sendable {
    let text: String

    static func parse(log: String) -> ReferenceAssetBuildProgress? {
        for rawLine in log.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.hasPrefix("[refasset] ") else { continue }
            let rest = String(line.dropFirst("[refasset] ".count))
            if rest.hasPrefix("complete ") {
                return ReferenceAssetBuildProgress(text: "Finalizing reference asset outputs…")
            }
            if rest.hasPrefix("wrote ") {
                let target = rest.dropFirst("wrote ".count).split(separator: " ").first.map(String.init) ?? "artifact"
                return ReferenceAssetBuildProgress(text: "Wrote \(target) on the cloud GPU.")
            }
            if rest.hasPrefix("encoded ") {
                let detail = String(rest.dropFirst("encoded ".count))
                return ReferenceAssetBuildProgress(text: "Encoding on the cloud GPU: \(detail)")
            }
            if rest.hasPrefix("starting") {
                return ReferenceAssetBuildProgress(text: "Loading MiniMax H3 VAE on the cloud GPU…")
            }
        }
        return nil
    }

    static func errorMessage(log: String) -> String? {
        let prefix = "[refasset] error:"
        for rawLine in log.split(separator: "\n").reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix(prefix) {
                let detail = line.dropFirst(prefix.count).trimmingCharacters(in: .whitespaces)
                if !detail.isEmpty { return detail }
            }
        }
        return nil
    }
}
