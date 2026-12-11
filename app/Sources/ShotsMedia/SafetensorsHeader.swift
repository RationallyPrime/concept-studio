import CoreFoundation
import Foundation

/// Validates and reads the header of a `.safetensors` container without loading tensor payloads into RAM.
public enum SafetensorsHeader {
    private static let maxHeaderBytes: UInt64 = 64 * 1024 * 1024
    private static let dtypeByteSizes: [String: UInt64] = [
        "BOOL": 1, "U8": 1, "I8": 1, "F8_E5M2": 1, "F8_E4M3": 1,
        "I16": 2, "U16": 2, "F16": 2, "BF16": 2,
        "I32": 4, "U32": 4, "F32": 4,
        "I64": 8, "U64": 8, "F64": 8,
    ]

    public struct Parsed: Sendable {
        public var headerByteCount: UInt64
        public var tensorNames: [String]
        public var tensorShapes: [String: [Int]]
        public var metadata: [String: String]
    }

    public enum ReadError: Error, LocalizedError, Sendable {
        case symbolicLink
        case unreadable
        case emptyOrTruncated
        case invalidHeaderLength
        case invalidJSONObject
        case emptyHeader
        case invalidMetadata
        case invalidTensorEntry(String)
        case overlappingTensors
        case noTensors

        public var errorDescription: String? {
            switch self {
            case .symbolicLink: "is a symbolic link."
            case .unreadable: "couldn't be opened."
            case .emptyOrTruncated: "is empty or truncated."
            case .invalidHeaderLength: "has an invalid safetensors header length."
            case .invalidJSONObject: "has a safetensors header that isn't a JSON object."
            case .emptyHeader: "has an empty safetensors header."
            case .invalidMetadata: "has invalid safetensors __metadata__."
            case let .invalidTensorEntry(name): "has an invalid tensor entry \"\(name)\"."
            case .overlappingTensors: "has overlapping tensor byte ranges."
            case .noTensors: "has no tensors."
            }
        }
    }

    public static func read(at url: URL) throws -> Parsed {
        if (try? FileManager.default.destinationOfSymbolicLink(atPath: url.path)) != nil {
            throw ReadError.symbolicLink
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { throw ReadError.unreadable }
        defer { try? handle.close() }

        let fileSize: UInt64
        do {
            fileSize = try handle.seekToEnd()
            try handle.seek(toOffset: 0)
        } catch {
            throw ReadError.unreadable
        }
        guard fileSize >= 8, let prefix = try? handle.read(upToCount: 8), prefix.count == 8 else {
            throw ReadError.emptyOrTruncated
        }
        var headerLength: UInt64 = 0
        for (shift, byte) in prefix.enumerated() {
            headerLength |= UInt64(byte) << UInt64(shift * 8)
        }
        guard headerLength > 0, headerLength <= maxHeaderBytes, headerLength <= fileSize - 8 else {
            throw ReadError.invalidHeaderLength
        }
        guard let headerData = try? handle.read(upToCount: Int(headerLength)),
              UInt64(headerData.count) == headerLength
        else { throw ReadError.emptyOrTruncated }
        guard let object = try? JSONSerialization.jsonObject(with: headerData) as? [String: Any] else {
            throw ReadError.invalidJSONObject
        }
        guard !object.isEmpty else { throw ReadError.emptyHeader }

        let metadata: [String: String]
        if let rawMeta = object["__metadata__"] {
            guard let stringMeta = rawMeta as? [String: String] else { throw ReadError.invalidMetadata }
            metadata = stringMeta
        } else {
            metadata = [:]
        }

        let dataSize = fileSize - 8 - headerLength
        let tensorNames = object.keys.filter { $0 != "__metadata__" }.sorted()
        guard !tensorNames.isEmpty else { throw ReadError.noTensors }
        var intervals: [(start: UInt64, end: UInt64)] = []
        var tensorShapes: [String: [Int]] = [:]
        for name in tensorNames {
            let validated = try validateTensor(name: name, raw: object[name], dataSize: dataSize)
            intervals.append((validated.start, validated.end))
            tensorShapes[name] = validated.shape
        }
        intervals.sort { $0.start != $1.start ? $0.start < $1.start : $0.end < $1.end }
        for index in intervals.indices.dropFirst() where intervals[index - 1].end > intervals[index].start {
            throw ReadError.overlappingTensors
        }
        return Parsed(
            headerByteCount: headerLength, tensorNames: tensorNames, tensorShapes: tensorShapes, metadata: metadata
        )
    }

    private static func validateTensor(
        name: String,
        raw: Any?,
        dataSize: UInt64
    ) throws -> (start: UInt64, end: UInt64, shape: [Int]) {
        guard let entry = raw as? [String: Any],
              let dtype = entry["dtype"] as? String,
              let elementBytes = dtypeByteSizes[dtype],
              let rawShape = entry["shape"] as? [Any],
              let rawOffsets = entry["data_offsets"] as? [Any],
              rawOffsets.count == 2,
              let start = nonNegativeUInt64(rawOffsets[0]),
              let end = nonNegativeUInt64(rawOffsets[1]),
              start <= end,
              end <= dataSize
        else { throw ReadError.invalidTensorEntry(name) }

        var elementCount: UInt64 = 1
        var shape: [Int] = []
        shape.reserveCapacity(rawShape.count)
        for dimRaw in rawShape {
            guard let dim = nonNegativeUInt64(dimRaw), let intDim = Int(exactly: dim) else {
                throw ReadError.invalidTensorEntry(name)
            }
            let product = elementCount.multipliedReportingOverflow(by: dim)
            guard !product.overflow else { throw ReadError.invalidTensorEntry(name) }
            elementCount = product.partialValue
            shape.append(intDim)
        }
        let expectedBytes = elementCount.multipliedReportingOverflow(by: elementBytes)
        guard !expectedBytes.overflow, end - start == expectedBytes.partialValue else {
            throw ReadError.invalidTensorEntry(name)
        }
        return (start, end, shape)
    }

    private static func nonNegativeUInt64(_ value: Any) -> UInt64? {
        guard let number = value as? NSNumber else { return nil }
        if CFGetTypeID(number) == CFBooleanGetTypeID() { return nil }
        let doubleValue = number.doubleValue
        guard doubleValue.isFinite, doubleValue >= 0, floor(doubleValue) == doubleValue else { return nil }
        let signed = number.int64Value
        guard signed >= 0 else { return nil }
        return UInt64(signed)
    }
}
