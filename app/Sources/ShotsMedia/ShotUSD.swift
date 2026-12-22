import Foundation
import PrevisCore

/// One blocked shot as a USD layer: every body and set piece where Blockout puts it on every frame, and the camera
/// it is seen through. Metres, Y up and 24 fps as in Blockout, with USD time code 0 on the shot's first frame.
struct ShotUSD {
    static let idProperty = "conceptstudio_id"
    static let shotProperty = "conceptstudio_shot"

    /// What USD has no place for. The setup script reads it back from the layer.
    struct Details: Encodable {
        let id: ShotID
        let name: String
        let width: Int
        let height: Int
        let fps: Int
        let frames: Int
        let sensor: Sensor
        let cues: [Cue]
    }

    struct Cue: Encodable {
        let frame: Int
        let name: String
    }

    private let details: Details
    private let frames: [SceneFrame]
    /// Taken names in lowercase. The material folder is beside the entities.
    private var names: Set<String> = ["_materials"]
    private var materials: [RGB: String] = [:]
    private var lines: [String] = []

    /// The layer's text. `frames` has at least one frame.
    static func layer(_ details: Details, frames: [SceneFrame]) throws -> String {
        var layer = ShotUSD(details: details, frames: frames)
        try layer.compose()
        return layer.lines.joined(separator: "\n") + "\n"
    }

    private mutating func compose() throws {
        lines = [
            "#usda 1.0", "(", "    defaultPrim = \"Shot\"", "    metersPerUnit = 1", "    upAxis = \"Y\"",
            "    timeCodesPerSecond = \(FrameGrid.fps)", "    framesPerSecond = \(FrameGrid.fps)",
            "    startTimeCode = 0", "    endTimeCode = \(frames.count - 1)", ")", "",
        ]
        open("def Xform \"Shot\"", at: 0)
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        try property(Self.shotProperty, String(bytes: encoder.encode(details), encoding: .utf8) ?? "", at: 1)
        camera()
        // Everyone in the scene is in every frame, with the same parts in the same order.
        for index in frames[0].entities.indices {
            entity(index)
        }
        open("def Scope \"_materials\"", at: 1)
        for (color, name) in materials.sorted(by: { $0.value < $1.value }) {
            material(name, color)
        }
        close(at: 1)
        close(at: 0)
    }

    // MARK: Camera

    private mutating func camera() {
        open("def Camera \"\(name("Shot camera"))\"", at: 1)
        let cameras = frames.map(\.camera)
        // USD measures a lens in tenths of a scene unit, and the scene unit is a metre.
        let unit = 0.01
        // The part of the sensor the canvas uses. Its height and the lens give the field of view Studio frames with.
        let height = 2 * cameras[0].focalLength * tan(cameras[0].verticalFOV / 2)
        let aspect = Double(details.width) / Double(details.height)
        value("token projection", ["\"perspective\""], at: 2)
        value("float verticalAperture", [Self.number(height * unit)], at: 2)
        value("float horizontalAperture", [Self.number(height * aspect * unit)], at: 2)
        value("float2 clippingRange", ["(\(CameraFrame.near), \(CameraFrame.far))"], at: 2)
        value("float focalLength", cameras.map { Self.number($0.focalLength * unit) }, at: 2)
        if cameras.contains(where: { $0.focusDistance != nil }) {
            // Zero means that nothing is out of focus.
            value("float focusDistance", cameras.map { Self.number($0.focusDistance ?? 0) }, at: 2)
        }
        transform(cameras.map { Self.placed($0.position, $0.orientation) }, at: 2)
        close(at: 1)
    }

    // MARK: Bodies

    private mutating func entity(_ index: Int) {
        let poses = frames.map { $0.entities[index] }
        let title = name(poses[0].name)
        open("def Xform \"\(title)\"", at: 1)
        property(Self.idProperty, poses[0].id, at: 2)
        let places = poses.map { Self.placed($0.position, .yaw($0.heading)) }
        transform(places, at: 2)
        for (index, part) in poses[0].parts.enumerated() {
            // Blender shows one flat list of names, so a part says whose it is.
            let mesh = name(title + "_" + part.id)
            open("def Mesh \"\(mesh)\" (prepend apiSchemas = [\"MaterialBindingAPI\"])", at: 2)
            surface(PartMesh(part.shape), part.color)
            transform(zip(poses, places).map { pose, place in place.inverse * pose.parts[index].transform }, at: 3)
            close(at: 2)
        }
        close(at: 1)
    }

    private mutating func surface(_ mesh: PartMesh, _ color: RGB) {
        value("uniform token subdivisionScheme", ["\"none\""], at: 3)
        value("point3f[] points", ["[" + mesh.points.map(Self.vector).joined(separator: ", ") + "]"], at: 3)
        value("int[] faceVertexCounts", ["\(mesh.faces.map(\.count))"], at: 3)
        value("int[] faceVertexIndices", ["\(mesh.faces.flatMap(\.self))"], at: 3)
        let material = materials[color] ?? "Colour_\(materials.count + 1)"
        materials[color] = material
        lines.append(Self.indent(3) + "rel material:binding = </Shot/_materials/\(material)>")
    }

    private mutating func material(_ name: String, _ color: RGB) {
        // Studio's colours are for a screen. A shader wants light.
        let light = [color.r, color.g, color.b].map { $0 <= 0.04045 ? $0 / 12.92 : pow(($0 + 0.055) / 1.055, 2.4) }
        open("def Material \"\(name)\"", at: 2)
        let surface = "</Shot/_materials/\(name)/Surface.outputs:surface>"
        lines.append(Self.indent(3) + "token outputs:surface.connect = " + surface)
        open("def Shader \"Surface\"", at: 3)
        value("uniform token info:id", ["\"UsdPreviewSurface\""], at: 4)
        value("color3f inputs:diffuseColor", [Self.vector(Vec3(light[0], light[1], light[2]))], at: 4)
        value("float inputs:roughness", ["0.8"], at: 4)
        lines.append(Self.indent(4) + "token outputs:surface")
        close(at: 3)
        close(at: 2)
    }

    // MARK: Text

    private mutating func transform(_ matrices: [Mat4], at depth: Int) {
        value("matrix4d xformOp:transform", matrices.map(Self.matrix), at: depth)
        value("uniform token[] xformOpOrder", ["[\"xformOp:transform\"]"], at: depth)
    }

    private mutating func property(_ name: String, _ text: String, at depth: Int) {
        value("custom string userProperties:\(name)", [Self.quoted(text)], at: depth)
    }

    /// One value when nothing changes, otherwise one for each frame.
    private mutating func value(_ attribute: String, _ samples: [String], at depth: Int) {
        guard let first = samples.first else { return }
        guard samples.contains(where: { $0 != first }) else {
            lines.append(Self.indent(depth) + attribute + " = " + first)
            return
        }
        lines.append(Self.indent(depth) + attribute + ".timeSamples = {")
        lines += samples.enumerated().map { Self.indent(depth + 1) + "\($0): \($1)," }
        lines.append(Self.indent(depth) + "}")
    }

    private mutating func open(_ prim: String, at depth: Int) {
        lines += [Self.indent(depth) + prim, Self.indent(depth) + "{"]
    }

    private mutating func close(at depth: Int) {
        lines.append(Self.indent(depth) + "}")
    }

    /// USD names are ASCII letters, digits and underscores. A second Nora becomes Nora_2.
    private mutating func name(_ title: String) -> String {
        let plain = title.applyingTransform(.toLatin, reverse: false)?.folding(
            options: .diacriticInsensitive,
            locale: nil
        )
        var name = String((plain ?? title).map { $0.isASCII && ($0.isLetter || $0.isNumber) ? $0 : "_" })
        if name.first.map(\.isNumber) ?? true { name = "_" + name }
        var candidate = name, number = 2
        while !names.insert(candidate.lowercased()).inserted {
            candidate = "\(name)_\(number)"
            number += 1
        }
        return candidate
    }

    private static func placed(_ position: Vec3, _ turn: Quat) -> Mat4 {
        .translation(position) * .rotation(turn)
    }

    private static func indent(_ depth: Int) -> String {
        String(repeating: "    ", count: depth)
    }

    /// A tenth of a micrometre is enough, and a still part then keeps one value.
    private static func number(_ value: Double) -> String {
        let rounded = (value * 1e7).rounded() / 1e7
        return "\(rounded == 0 ? 0 : rounded)"
    }

    private static func vector(_ value: Vec3) -> String {
        "(\(number(value.x)), \(number(value.y)), \(number(value.z)))"
    }

    /// USD writes the translation in the last row, which is Studio's last column.
    private static func matrix(_ matrix: Mat4) -> String {
        let rows = stride(from: 0, to: 16, by: 4).map { row in
            "(" + (row ..< row + 4).map { number(matrix.m[$0]) }.joined(separator: ", ") + ")"
        }
        return "( " + rows.joined(separator: ", ") + " )"
    }

    private static func quoted(_ text: String) -> String {
        let escaped = text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"" + escaped.components(separatedBy: .newlines).joined(separator: " ") + "\""
    }
}

/// A part's surface as polygons, wound counter-clockwise seen from outside.
struct PartMesh {
    private(set) var points: [Vec3] = []
    private(set) var faces: [[Int]] = []

    private static let sides = 24

    init(_ shape: PartShape) {
        switch shape {
        case let .box(size): box(size)
        case let .wedge(size): wedge(size)
        case let .cylinder(radius, height): lathe([(radius, -height / 2), (radius, height / 2)])
        case let .cone(radius, height): lathe([(radius, -height / 2), (0, height / 2)])
        case let .sphere(radius): lathe(Self.arc(radius, from: -.pi / 2, to: .pi / 2, steps: 12, lift: 0))
        case let .capsule(radius, length):
            lathe(Self.arc(radius, from: -.pi / 2, to: 0, steps: 6, lift: -length / 2)
                + Self.arc(radius, from: 0, to: .pi / 2, steps: 6, lift: length / 2))
        }
    }

    private static func arc(
        _ radius: Double, from start: Double, to end: Double, steps: Int, lift: Double
    ) -> [(Double, Double)] {
        (0 ... steps).map { step in
            let angle = start + (end - start) * Double(step) / Double(steps)
            let across = radius * cos(angle)
            return (across < 1e-9 ? 0 : across, lift + radius * sin(angle))
        }
    }

    private mutating func box(_ size: Vec3) {
        let (x, y, z) = (size.x / 2, size.y / 2, size.z / 2)
        points = [
            Vec3(-x, -y, z), Vec3(x, -y, z), Vec3(x, -y, -z), Vec3(-x, -y, -z),
            Vec3(-x, y, z), Vec3(x, y, z), Vec3(x, y, -z), Vec3(-x, y, -z),
        ]
        faces = [[0, 3, 2, 1], [4, 5, 6, 7], [0, 1, 5, 4], [1, 2, 6, 5], [2, 3, 7, 6], [3, 0, 4, 7]]
    }

    /// Rising toward −Z.
    private mutating func wedge(_ size: Vec3) {
        let (x, y, z) = (size.x / 2, size.y / 2, size.z / 2)
        points = [
            Vec3(-x, -y, z), Vec3(x, -y, z), Vec3(x, -y, -z), Vec3(-x, -y, -z), Vec3(x, y, -z), Vec3(-x, y, -z),
        ]
        faces = [[0, 3, 2, 1], [0, 1, 4, 5], [2, 3, 5, 4], [0, 5, 3], [1, 2, 4]]
    }

    /// Turns a profile of (radius, height) pairs, bottom to top, around Y. Open ends get a flat cap.
    private mutating func lathe(_ profile: [(radius: Double, height: Double)]) {
        let sides = Self.sides
        let rings = profile.map { ring -> [Int] in
            let first = points.count
            guard ring.radius > 0 else {
                points.append(Vec3(0, ring.height, 0))
                return [first]
            }
            points += (0 ..< sides).map { side in
                let angle = 2 * Double.pi * Double(side) / Double(sides)
                return Vec3(ring.radius * sin(angle), ring.height, ring.radius * cos(angle))
            }
            return Array(first ..< first + sides)
        }
        for (low, high) in zip(rings, rings.dropFirst()) {
            for side in 0 ..< sides {
                let next = (side + 1) % sides
                switch (low.count, high.count) {
                case (1, _): faces.append([low[0], high[next], high[side]])
                case (_, 1): faces.append([low[side], low[next], high[0]])
                default: faces.append([low[side], low[next], high[next], high[side]])
                }
            }
        }
        if let bottom = rings.first, bottom.count > 1 { faces.append(bottom.reversed()) }
        if let top = rings.last, top.count > 1 { faces.append(top) }
    }
}
