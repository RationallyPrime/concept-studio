import ConceptCore
import Foundation

struct SafetensorsTensor: Equatable, Sendable {
    let dtype: String
    let shape: [Int]
    let data: Data

    static func elementSize(for dtype: String) -> Int? {
        switch dtype {
        case "BOOL", "U8", "I8", "F8_E5M2", "F8_E4M3": 1
        case "I16", "U16", "F16", "BF16": 2
        case "I32", "U32", "F32": 4
        case "I64", "U64", "F64": 8
        default: nil
        }
    }

    static func expectedByteCount(dtype: String, shape: [Int]) throws -> Int {
        guard let unit = elementSize(for: dtype) else {
            throw StudioError.message("Unsupported safetensors dtype ‘\(dtype)’.")
        }
        var count = 1
        for dim in shape {
            guard dim >= 0 else { throw StudioError.message("Safetensors shape contains negative dimension \(dim).") }
            let (product, overflow) = count.multipliedReportingOverflow(by: dim)
            guard !overflow else { throw StudioError.message("Safetensors tensor shape overflows addressable memory.") }
            count = product
        }
        let (bytes, overflow) = count.multipliedReportingOverflow(by: unit)
        guard !overflow else { throw StudioError.message("Safetensors tensor byte size overflows addressable memory.") }
        return bytes
    }
}

struct SafetensorsFile: Equatable, Sendable {
    static let maxHeaderBytes: UInt64 = 100_000_000

    var metadata: [String: String] = [:]
    var tensors: [String: SafetensorsTensor] = [:]

    static func read(from url: URL) throws -> SafetensorsFile {
        try read(from: Data(contentsOf: url, options: .mappedIfSafe))
    }

    static func read(from data: Data) throws -> SafetensorsFile {
        guard data.count >= 8 else {
            throw StudioError.message("File is too short to be a valid safetensors container.")
        }
        var headerLengthLE: UInt64 = 0
        _ = withUnsafeMutableBytes(of: &headerLengthLE) { dst in
            data.copyBytes(to: dst, from: 0 ..< 8)
        }
        let headerLength = UInt64(littleEndian: headerLengthLE)
        guard headerLength > 0, headerLength <= maxHeaderBytes, headerLength <= UInt64(data.count - 8) else {
            throw StudioError.message("Safetensors header length is invalid or truncated.")
        }
        let headerEnd = 8 + Int(headerLength)
        guard let header = try JSONValue(parsing: data.subdata(in: 8 ..< headerEnd)).objectValue else {
            throw StudioError.message("Safetensors header is not a JSON object.")
        }
        let payloadLength = data.count - headerEnd
        let metadata = try parseMetadata(from: header)
        let tensors = try parseTensors(from: header, data: data, payloadStart: headerEnd, payloadLength: payloadLength)
        return SafetensorsFile(metadata: metadata, tensors: tensors)
    }

    func serialized() throws -> Data {
        var header = JSONObject()
        if !metadata.isEmpty {
            let pairs = metadata.keys.sorted().map { ($0, JSONValue.string(metadata[$0] ?? "")) }
            header["__metadata__"] = .object(JSONObject(pairs))
        }
        let sortedKeys = tensors.keys.sorted()
        var totalBytes = 0
        for key in sortedKeys {
            guard let tensor = tensors[key] else { continue }
            let expected = try SafetensorsTensor.expectedByteCount(dtype: tensor.dtype, shape: tensor.shape)
            guard tensor.data.count == expected else {
                throw StudioError.message(
                    "Tensor ‘\(key)’ byte count (\(tensor.data.count)) does not match \(tensor.dtype) \(tensor.shape)."
                )
            }
            totalBytes += expected
        }
        var payload = Data(capacity: totalBytes)
        var offset = 0
        for key in sortedKeys {
            guard let tensor = tensors[key] else { continue }
            let start = offset
            let end = start + tensor.data.count
            offset = end
            header[key] = .object([
                "dtype": .string(tensor.dtype),
                "shape": .array(tensor.shape.map(JSONValue.int)),
                "data_offsets": .array([.int(start), .int(end)]),
            ])
            payload.append(tensor.data)
        }
        var headerBytes = JSONValue.object(header).pythonDumpsData()
        let remainder = headerBytes.count % 8
        if remainder != 0 { headerBytes.append(contentsOf: [UInt8](repeating: 0x20, count: 8 - remainder)) }
        var headerLenLE = UInt64(headerBytes.count).littleEndian
        var output = Data(capacity: 8 + headerBytes.count + payload.count)
        withUnsafeBytes(of: &headerLenLE) { output.append(contentsOf: $0) }
        output.append(headerBytes)
        output.append(payload)
        return output
    }

    func write(to url: URL) throws {
        try AtomicFile.write(serialized(), to: url)
    }

    private static func parseMetadata(from header: JSONObject) throws -> [String: String] {
        guard let metaValue = header["__metadata__"] else { return [:] }
        guard let metaObject = metaValue.objectValue else {
            throw StudioError.message("Safetensors __metadata__ must be a JSON object.")
        }
        var result: [String: String] = [:]
        for (key, value) in metaObject.pairs {
            guard let text = value.stringValue else {
                throw StudioError.message("Safetensors metadata entry ‘\(key)’ must be a string.")
            }
            result[key] = text
        }
        return result
    }

    private static func parseTensors(
        from header: JSONObject,
        data: Data,
        payloadStart: Int,
        payloadLength: Int
    ) throws -> [String: SafetensorsTensor] {
        struct Span { let key: String; let start: Int; let end: Int }
        var spans: [Span] = []
        var tensors: [String: SafetensorsTensor] = [:]
        for (key, value) in header.pairs where key != "__metadata__" {
            guard let info = value.objectValue,
                  let dtype = info["dtype"]?.stringValue,
                  let shapeValues = info["shape"]?.arrayValue,
                  let offsets = info["data_offsets"]?.arrayValue, offsets.count == 2,
                  let start = offsets[0].intValue, let end = offsets[1].intValue else {
                throw StudioError.message("Malformed tensor descriptor ‘\(key)’ in safetensors header.")
            }
            let shape = try shapeValues.map { item -> Int in
                guard let dim = item.intValue else {
                    throw StudioError.message("Non-integer dimension in tensor ‘\(key)’.")
                }
                return dim
            }
            let expectedBytes = try SafetensorsTensor.expectedByteCount(dtype: dtype, shape: shape)
            guard start >= 0, end >= start, end <= payloadLength, (end - start) == expectedBytes else {
                throw StudioError.message("Out-of-bounds or mismatched data_offsets for tensor ‘\(key)’.")
            }
            spans.append(Span(key: key, start: start, end: end))
            tensors[key] = SafetensorsTensor(
                dtype: dtype,
                shape: shape,
                data: data.subdata(in: (payloadStart + start) ..< (payloadStart + end))
            )
        }
        var cursor = 0
        for span in spans.sorted(by: { ($0.start, $0.end) < ($1.start, $1.end) }) {
            guard span.start >= cursor else {
                throw StudioError.message("Overlapping tensor payload offsets at ‘\(span.key)’.")
            }
            cursor = span.end
        }
        return tensors
    }
}
