import Foundation

/// A JSON document node for the `afterword mcp` JSON-RPC layer. Integers keep their own case so request
/// IDs echo back exactly as the client sent them.
public enum MCPJSONValue: Sendable, Equatable, Hashable {
    case null
    case bool(Bool)
    case integer(Int64)
    case number(Double)
    case string(String)
    case array([MCPJSONValue])
    case object([String: MCPJSONValue])

    public subscript(key: String) -> MCPJSONValue? {
        guard case let .object(fields) = self else { return nil }
        return fields[key]
    }

    public var stringValue: String? {
        guard case let .string(value) = self else { return nil }
        return value
    }

    public var boolValue: Bool? {
        guard case let .bool(value) = self else { return nil }
        return value
    }

    public var objectValue: [String: MCPJSONValue]? {
        guard case let .object(fields) = self else { return nil }
        return fields
    }

    public var arrayValue: [MCPJSONValue]? {
        guard case let .array(items) = self else { return nil }
        return items
    }

    /// Whole numbers only: `20` and `20.0` read as 20, `20.5` does not.
    public var integerValue: Int64? {
        switch self {
        case let .integer(value):
            return value
        case let .number(value):
            guard value.isFinite, value.rounded() == value, abs(value) <= 9_007_199_254_740_992 else { return nil }
            return Int64(value)
        default:
            return nil
        }
    }

    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Single-line JSON (no pretty printing, so no raw newlines): the stdio framing for MCP.
    public func compactJSONString() throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(self)
        return String(decoding: data, as: UTF8.self)
    }

    public static func parse(_ text: String) throws -> MCPJSONValue {
        try JSONDecoder().decode(MCPJSONValue.self, from: Data(text.utf8))
    }

    /// Converts any `Encodable` (e.g. a tool's result struct) into a JSON node, using Afterword's
    /// millisecond ISO-8601 dates.
    public static func encoding<T: Encodable>(_ value: T) throws -> MCPJSONValue {
        let data = try AfterwordJSONCoding.makeEncoder().encode(value)
        return try JSONDecoder().decode(MCPJSONValue.self, from: data)
    }
}

extension MCPJSONValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if container.decodeNil() {
            self = .null
        } else if let value = try? container.decode(Bool.self) {
            self = .bool(value)
        } else if let value = try? container.decode(Int64.self) {
            self = .integer(value)
        } else if let value = try? container.decode(Double.self) {
            self = .number(value)
        } else if let value = try? container.decode(String.self) {
            self = .string(value)
        } else if let value = try? container.decode([MCPJSONValue].self) {
            self = .array(value)
        } else if let value = try? container.decode([String: MCPJSONValue].self) {
            self = .object(value)
        } else {
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unsupported JSON value")
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case let .bool(value): try container.encode(value)
        case let .integer(value): try container.encode(value)
        case let .number(value): try container.encode(value)
        case let .string(value): try container.encode(value)
        case let .array(value): try container.encode(value)
        case let .object(value): try container.encode(value)
        }
    }
}

extension MCPJSONValue: ExpressibleByStringLiteral, ExpressibleByBooleanLiteral, ExpressibleByIntegerLiteral,
    ExpressibleByFloatLiteral, ExpressibleByArrayLiteral, ExpressibleByDictionaryLiteral, ExpressibleByNilLiteral {
    public init(stringLiteral value: String) { self = .string(value) }
    public init(floatLiteral value: Double) { self = .number(value) }
    public init(booleanLiteral value: Bool) { self = .bool(value) }
    public init(integerLiteral value: Int64) { self = .integer(value) }
    public init(arrayLiteral elements: MCPJSONValue...) { self = .array(elements) }
    public init(dictionaryLiteral elements: (String, MCPJSONValue)...) {
        self = .object(Dictionary(elements, uniquingKeysWith: { _, last in last }))
    }
    public init(nilLiteral: ()) { self = .null }
}
