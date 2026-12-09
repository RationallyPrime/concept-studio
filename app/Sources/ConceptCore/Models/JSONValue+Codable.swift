import Foundation

extension JSONObject: Codable {
    public init(from decoder: Decoder) throws {
        let values = try decoder.singleValueContainer().decode([String: JSONValue].self)
        self.init(values.sorted { $0.key < $1.key }.map { ($0.key, $0.value) })
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(Dictionary(uniqueKeysWithValues: pairs.map { ($0.key, $0.value) }))
    }
}

extension JSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let value = try decoder.singleValueContainer()
        if value.decodeNil() {
            self = .null
            return
        }
        if let bool = try? value.decode(Bool.self) {
            self = .bool(bool)
            return
        }
        if let integer = try? value.decode(Int.self) {
            self = .int(integer)
            return
        }
        if let decimal = try? value.decode(Double.self) {
            self = .double(decimal)
            return
        }
        if let string = try? value.decode(String.self) {
            self = .string(string)
            return
        }
        if let array = try? value.decode([JSONValue].self) {
            self = .array(array)
            return
        }
        self = try .object(value.decode(JSONObject.self))
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .int(value): try container.encode(value)
        case let .double(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}
