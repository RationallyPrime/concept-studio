import ConceptCore
import Foundation
import ShotsMedia
import SwiftUI

struct PictureSource: Identifiable {
    let id = UUID()
    let name: String
    let file: URL?
    let data: Data?
    /// The rehearsal frame this picture shows or was made from.
    var staging: PictureReceipt.Staging?

    init(file: URL, name: String? = nil) {
        self.file = file
        self.name = name ?? file.lastPathComponent
        data = nil
    }

    init(png: Data, name: String) {
        data = png
        self.name = name
        file = nil
    }

    func input() throws -> PictureInput {
        if let data { return try PictureInput(name: name, png: Images.providerImage(data, suffix: ".png").data) }
        guard let file else { throw StudioError.message("Choose a picture.") }
        let granted = file.startAccessingSecurityScopedResource()
        defer { if granted { file.stopAccessingSecurityScopedResource() } }
        let png = try Images.providerImage(Data(contentsOf: file), suffix: ".png").data
        return PictureInput(name: name, png: png)
    }
}

extension PictureReceipt {
    static func sidecar(_ file: URL) -> URL {
        file.appendingPathExtension("ai.json")
    }

    func write(beside url: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.sidecar(url), options: .atomic)
    }

    static func read(_ url: URL) -> Self? {
        read(sidecar: sidecar(url))
    }

    static func read(sidecar file: URL) -> Self? {
        guard let properties = try? file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              properties.isRegularFile == true, properties.isSymbolicLink != true,
              let data = try? Data(contentsOf: file) else { return nil }
        return try? JSONDecoder().decode(Self.self, from: data)
    }
}

extension GeneratedPicture {
    var filename: String {
        "AI-\(receipt.recipe.model.title)-\(id.uuidString.prefix(10)).png"
    }

    func withFile<Result>(_ body: (URL) throws -> Result) throws -> Result {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(filename)
        try png.write(to: file, options: .withoutOverwriting)
        defer { try? FileManager.default.removeItem(at: file) }
        return try body(file)
    }
}

extension View {
    func pictureMark(_ file: URL?) -> some View {
        overlay(alignment: .topTrailing) {
            if let file, FileManager.default.fileExists(atPath: PictureReceipt.sidecar(file).path) {
                Label("AI", systemImage: "sparkles").font(.caption2.bold())
                    .padding(.horizontal, 6).padding(.vertical, 3)
                    .background(.regularMaterial, in: Capsule()).padding(5)
                    .help("Made or edited with AI").allowsHitTesting(false)
            }
        }
    }
}

enum PicturePurpose {
    case asset(ReferenceAssetRole), first, last, plate, training
    static var all: [PicturePurpose] {
        ReferenceAssetRole.allCases.map(asset) + [.first, .last, .plate, .training]
    }

    var preference: String {
        let name = switch self {
        case let .asset(role): "asset." + role.rawValue
        case .first: "first"
        case .last: "last"
        case .plate: "plate"
        case .training: "training"
        }
        return "picture.model." + name
    }

    var suggestions: [(String, String)] {
        let white = ("Isolate on white", "Keep the subject intact. Replace only the background with pure white.")
        let clean = (
            "Clean plate",
            "Remove people and temporary clutter. Preserve the camera, lighting and architecture."
        )
        switch self {
        case .asset(.character):
            let person = "Keep the same person and natural proportions. Use soft, even lighting on white. "
            return [
                (
                    "Full length",
                    person + "Show the entire person, facing the camera in a white T-shirt and fitted jeans. "
                        + "Include both shoes. Relax hands at the sides."
                ),
                (
                    "Profile",
                    person + "Make a true side profile portrait facing left, head and shoulders, face unobstructed."
                ),
                (
                    "Three-quarter",
                    person + "Head-and-shoulders portrait. Turn the face 45 degrees toward the right of the frame. "
                        + "The nose points right, the far cheek looks narrower and both eyes are visible. "
                        + "Look in the direction the nose points."
                ),
                white,
            ]
        case .asset(.outfit):
            return [
                (
                    "Show on a person",
                    "Show the complete outfit worn by a real person against white. "
                        + "Preserve cut, colours, patterns and accessories. Include shoes and leave out mannequins."
                ),
                white,
            ]
        case .asset(.location), .plate:
            return [
                clean,
                ("Another angle", "Show the same place from the opposite corner. Preserve lighting and layout."),
            ]
        case .asset(.subject), .asset(.item): return [white]
        default: return []
        }
    }
}

extension ProductionProject {
    mutating func keepPicture(_ result: GeneratedPicture, for assetID: UUID) throws {
        try result.withFile { file in
            try result.receipt.write(beside: file)
            defer { try? FileManager.default.removeItem(at: PictureReceipt.sidecar(file)) }
            try addPictures([file], cuts: [:], to: assetID)
        }
    }
}
