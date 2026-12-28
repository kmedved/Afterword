import Foundation

public enum AfterwordJSONCoding {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(formatMillisecondTimestamp(date))
        }
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)

            if let date = try? Date(
                string,
                strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true)
            ) {
                return millisecondRounded(date)
            }
            if let date = try? Date(
                string,
                strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: false)
            ) {
                return date
            }

            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Invalid ISO-8601 date string: \(string)"
            )
        }
        return decoder
    }

    /// Rounds to the nearest whole millisecond (the precision stored on disk and in CloudKit).
    public static func millisecondRounded(_ date: Date) -> Date {
        Date(timeIntervalSince1970: (date.timeIntervalSince1970 * 1_000.0).rounded() / 1_000.0)
    }

    /// Whole milliseconds since 1970, to compare dates by: two `Date`s of one millisecond can still differ in their last
    /// bit after a trip through CloudKit or JSON.
    public static func milliseconds(_ date: Date) -> Int64 {
        Int64((date.timeIntervalSince1970 * 1_000.0).rounded())
    }

    /// ISO-8601 UTC timestamp with exactly three fractional digits, rounded to the nearest millisecond.
    ///
    /// Built from integer milliseconds: formatting a `Date` directly truncates, and binary floating point
    /// makes e.g. `.334` read back as `.33399…`, so every decode/encode round trip could lose 1 ms.
    public static func formatMillisecondTimestamp(_ date: Date) -> String {
        let totalMs = milliseconds(date)
        var wholeSeconds = totalMs / 1_000
        var fraction = totalMs % 1_000
        if fraction < 0 {
            fraction += 1_000
            wholeSeconds -= 1
        }
        let base = Date(timeIntervalSince1970: TimeInterval(wholeSeconds))
            .formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: false))
        guard base.hasSuffix("Z") else { return base }
        return String(base.dropLast()) + String(format: ".%03dZ", Int(fraction))
    }
}

/// A stored value that decodes as empty (`[]`, `[:]`, `false`, `0`) when an older build's file doesn't have it.
@propertyWrapper
public struct OrEmpty<Value: Codable & EmptyByDefault>: Codable {
    public var wrappedValue: Value

    public init(wrappedValue: Value = Value()) { self.wrappedValue = wrappedValue }
    public init(from decoder: Decoder) throws { wrappedValue = try Value(from: decoder) }
    public func encode(to encoder: Encoder) throws { try wrappedValue.encode(to: encoder) }
}

extension OrEmpty: Sendable where Value: Sendable {}

public protocol EmptyByDefault { init() }
extension Set: EmptyByDefault {}
extension Dictionary: EmptyByDefault {}
extension Bool: EmptyByDefault {}
extension Int: EmptyByDefault {}

extension KeyedDecodingContainer {
    /// Reads a saved setting into `value`, which keeps what it has (its default) when the key is missing or holds
    /// something this build can't read. So neither an older file nor a newer one loses the other settings.
    func read<Value: Decodable>(_ key: Key, into value: inout Value) {
        if let saved = try? decodeIfPresent(Value.self, forKey: key) { value = saved }
    }

    public func decode<Value>(_: OrEmpty<Value>.Type, forKey key: Key) throws -> OrEmpty<Value> {
        try decodeIfPresent(OrEmpty<Value>.self, forKey: key) ?? OrEmpty()
    }
}
