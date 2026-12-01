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

    /// ISO-8601 UTC timestamp with exactly three fractional digits, rounded to the nearest millisecond.
    ///
    /// Built from integer milliseconds: formatting a `Date` directly truncates, and binary floating point
    /// makes e.g. `.334` read back as `.33399…`, so every decode/encode round trip could lose 1 ms.
    public static func formatMillisecondTimestamp(_ date: Date) -> String {
        let totalMs = Int64((date.timeIntervalSince1970 * 1_000.0).rounded())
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
