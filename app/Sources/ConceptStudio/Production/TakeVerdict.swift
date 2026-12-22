import ConceptCore
import CryptoKit
import Foundation
import ShotsMedia

/// What the director decided about a take, and why. A change of mind adds another; nothing is rewritten.
struct TakeVerdict: Codable, Equatable, Identifiable, Sendable {
    enum Decision: String, Codable, Sendable {
        case approved, rejected
        /// Takes back the last verdict.
        case undecided
    }

    var id = UUID()
    let decision: Decision
    let reason: String
    var date = Date()
}

/// The appearance a take was made with, as it stood when the take was frozen.
struct TakeAppearance: Codable, Equatable, Sendable {
    let assetID: UUID
    let slug: String
    let title: String
    let version: String
    /// The RefPack build the take was sent, when it used one.
    let buildID: String?
    /// The World version the film held, for an appearance that came from it.
    var worldVersion: String?
}

extension ProductionAsset {
    /// Changes when something a render can see changes. Names are in it because prompts use them. The appearance's
    /// label, the voice and where the files sit are not.
    var version: String {
        struct Seen: Encodable {
            let name: String
            let role: ReferenceAssetRole
            let description: String
            let adapterID: UUID?
            let importedAdapters: [UUID]
            let pictures: [[String]]
            let clip: String?
        }
        let seen = Seen(
            name: name, role: role, description: description, adapterID: adapterID,
            importedAdapters: hubAdapters.map(\.id),
            pictures: pictures.map { picture in
                [picture.original, picture.approvedCut].compactMap(\.self).map { ($0 as NSString).lastPathComponent }
            },
            clip: clip?.sha256
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = (try? encoder.encode(seen)) ?? Data()
        return SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension ProductionProject {
    /// A RefPack route without a chosen build sends the newest one, so that is the build recorded.
    func appearances(for routes: [ShotRoute]) -> [TakeAppearance] {
        routes.compactMap { route in
            assets.first { $0.slug == route.slug }.map { asset in
                let build = route.method == .refpack ? try? refPackRecord(for: route, asset: asset) : nil
                return appearance(asset, buildID: build?.buildDirectory.lastPathComponent)
            }
        }
    }

    /// A reference sheet is what LTX sees, whatever the shot's own list says. It carries no RefPack.
    func appearances(in panels: [ShotReferenceSheet.ApprovedPanel]) -> [TakeAppearance] {
        let used = Set(panels.compactMap { panel -> String? in
            if case let .assetPicture(slug, _) = panel.source { slug } else { nil }
        })
        return assets.filter { used.contains($0.slug) }.map { appearance($0, buildID: nil) }
    }

    private func appearance(_ asset: ProductionAsset, buildID: String?) -> TakeAppearance {
        let shared = entry(of: asset).flatMap { world?.entries[$0.id.uuidString] } != nil
        return TakeAppearance(
            assetID: asset.id, slug: asset.slug, title: asset.title, version: asset.version, buildID: buildID,
            worldVersion: shared ? world?.version : nil
        )
    }

    /// The appearances that have changed since the take was made. Nil when the take never recorded them.
    func changedAppearances(since take: TakeRecord) -> [String]? {
        take.appearances?.compactMap { used in
            guard let current = assets.first(where: { $0.id == used.assetID }) else {
                return "\(used.title) is no longer in Cast & World."
            }
            if let build = used.buildID, let latest = refPackBuilds(slug: used.slug).first,
               latest.buildDirectory.lastPathComponent != build {
                return "\(current.title) has a newer RefPack."
            }
            return current.version == used.version ? nil : "\(current.title) has changed."
        }
    }

    func verdicts(sceneID: String, take: TakeRecord) throws -> [TakeVerdict] {
        let file = try verdictFile(sceneID: sceneID, take: take)
        guard FileManager.default.fileExists(atPath: file.path) else { return [] }
        return try JSONDecoder().decode([TakeVerdict].self, from: Data(contentsOf: file))
    }

    /// The verdict that stands, or nil when there is none or it was taken back.
    func verdict(sceneID: String, take: TakeRecord) throws -> TakeVerdict? {
        try verdicts(sceneID: sceneID, take: take).last.flatMap { $0.decision == .undecided ? nil : $0 }
    }

    /// A rejection needs its reason: it is what stops the next attempt repeating the mistake.
    @discardableResult
    func addVerdict(
        _ decision: TakeVerdict.Decision, reason: String, sceneID: String, take: TakeRecord
    ) throws -> TakeVerdict {
        try requireWritableScene(sceneID)
        let words = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        guard decision != .rejected || !words.isEmpty else {
            throw StudioError.message("Say what is wrong with this take.")
        }
        let verdict = TakeVerdict(decision: decision, reason: words)
        let saved = try verdicts(sceneID: sceneID, take: take) + [verdict]
        try AtomicFile.write(JSONEncoder().encode(saved), to: verdictFile(sceneID: sceneID, take: take))
        return verdict
    }

    private func verdictFile(sceneID: String, take: TakeRecord) throws -> URL {
        try takeFolder(sceneID: sceneID, shotID: take.shotID, id: take.id).appendingPathComponent("verdicts.json")
    }
}
