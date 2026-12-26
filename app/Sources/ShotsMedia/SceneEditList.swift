import AVFoundation
import Foundation

enum SceneEditList {
    /// A delivered copy of one source. It starts at zero and runs for `duration`; `path` is relative to the XML.
    struct Copy {
        let name: String
        let path: String
        let duration: CMTime
    }

    /// Every asset points at a delivered copy, never at the project's original media.
    static func document(_ cut: SceneCut, gainDB: Double, copies: [URL: Copy]) throws -> XMLDocument {
        let root = element("fcpxml", ["version": "1.10"])
        let resources = element("resources", parent: root)
        addFormat("r1", size: cut.size, cadence: cut.frameDuration, to: resources)
        let library = element("library", parent: root)
        let event = element("event", ["name": cut.name], parent: library)
        let project = element("project", ["name": cut.name], parent: event)
        let sequence = element(
            "sequence",
            [
                "format": "r1",
                "duration": time(cut.duration),
                "tcStart": "0s",
                "tcFormat": "NDF",
                "audioLayout": "stereo",
                "audioRate": "48k",
            ],
            parent: project
        )
        let spine = element("spine", parent: sequence)
        var ids: [URL: String] = [:]
        for p in cut.placements {
            let timing = ["name": p.name, "offset": time(p.offset), "duration": time(p.duration)]
            guard let source = p.source, p.issue == nil else {
                var gap = timing
                // The issue text names the take and its output file; a delivered file must not carry those.
                gap["name"] = "\(p.name) — missing media"
                element("gap", gap, parent: spine)
                continue
            }
            guard let copy = copies[source.url] else {
                throw ShotsMediaError("\(p.name) has no delivery copy.")
            }
            let id: String
            if let existing = ids[source.url] {
                id = existing
            } else {
                let index = ids.count * 2 + 2
                let format = "r\(index)"
                id = "r\(index + 1)"
                ids[source.url] = id
                addFormat(format, size: source.size, cadence: source.frameDuration, to: resources)
                let asset = element("asset", [
                    "id": id, "name": copy.name, "format": format, "hasVideo": "1",
                    "start": "0s", "duration": time(copy.duration),
                    "hasAudio": source.hasAudio ? "1" : "0",
                ], parent: resources)
                element("media-rep", ["kind": "original-media", "src": copy.path], parent: asset)
            }
            var attributes = timing
            // A copy starts at zero, so source times shift by the span's start.
            let shift = source.span.start
            attributes["start"] = time(p.range.start - shift)
            attributes["ref"] = id
            let clip = element("asset-clip", attributes, parent: spine)
            if p.range.duration != p.duration {
                let map = element("timeMap", parent: clip)
                for (local, original) in [(p.range.start, p.range.start), (p.range.start + p.duration, p.range.end)] {
                    element("timept", [
                        "time": time(local - shift), "value": time(original - shift), "interp": "linear",
                    ], parent: map)
                }
            }
            if let crop = p.crop, let framing = framing(crop, source: source.size, canvas: cut.size) {
                element("adjust-transform", framing, parent: clip)
            }
            let gain = gainDB + p.gainDB
            if source.hasAudio, gain != 0 {
                element("adjust-volume", ["amount": "\(gain)dB"], parent: clip)
            }
        }
        let document = XMLDocument(rootElement: root)
        document.version = "1.0"
        document.characterEncoding = "UTF-8"
        let dtd = XMLDTD()
        dtd.name = "fcpxml"
        document.dtd = dtd
        return document
    }

    /// The placement's crop as the editor's own scale and position, the same framing `SceneMovie` renders:
    /// the crop fills the sequence frame around its centre. The media copy stays whole, so the editor can
    /// still reframe. Position is in percent of the sequence height, origin at the centre, y upwards; scale
    /// multiplies the editor's default fit of the source into the sequence.
    private static func framing(_ crop: SceneCrop, source: CGSize, canvas: CGSize) -> [String: String]? {
        guard crop.isValid, !crop.isIdentity, source.width > 0, source.height > 0,
              canvas.width > 0, canvas.height > 0 else { return nil }
        let fit = min(canvas.width / source.width, canvas.height / source.height)
        let fill = max(canvas.width / (crop.width * source.width), canvas.height / (crop.height * source.height))
        let right = (crop.x + crop.width / 2 - 0.5) * source.width * fill
        let down = (crop.y + crop.height / 2 - 0.5) * source.height * fill
        let scale = number(fill / fit)
        return [
            "scale": "\(scale) \(scale)",
            "position": "\(number(-right / canvas.height * 100)) \(number(down / canvas.height * 100))",
        ]
    }

    private static func number(_ value: Double) -> String {
        let rounded = (value * 1_000_000).rounded() / 1_000_000
        return rounded == rounded.rounded() ? String(Int(rounded)) : String(rounded)
    }

    private static func addFormat(_ id: String, size: CGSize, cadence: CMTime, to resources: XMLElement) {
        element("format", [
            "id": id,
            "width": String(Int(size.width)),
            "height": String(Int(size.height)),
            "frameDuration": time(cadence),
        ], parent: resources)
    }

    private static func time(_ value: CMTime) -> String {
        var a = abs(value.value)
        var b = Int64(value.timescale)
        while b != 0 {
            (a, b) = (b, a % b)
        }
        return a == Int64(value.timescale) ? "\(value.value / a)s" :
            "\(value.value / a)/\(Int64(value.timescale) / a)s"
    }

    @discardableResult
    private static func element(
        _ name: String,
        _ attributes: [String: String] = [:],
        parent: XMLElement? = nil
    ) -> XMLElement {
        let node = XMLElement(name: name)
        node.setAttributesWith(attributes)
        parent?.addChild(node)
        return node
    }
}
