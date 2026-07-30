import Foundation

/// RFC 3339 timestamp handling for SCIM.
///
/// SCIM `DateTime` attributes are RFC 3339 timestamps (RFC 7643 §2.3.5).
/// Servers vary in whether they emit fractional seconds and whether they use
/// `Z` or a numeric UTC offset, so parsing accepts all four combinations while
/// serialization always emits the canonical `2008-01-23T04:56:22Z` form.
///
/// This type is built on `Date.ISO8601FormatStyle`, which is a `Sendable`
/// value type. The previous implementation used `ISO8601DateFormatter` — a
/// non-`Sendable` class — which had to be smuggled across isolation boundaries
/// with `nonisolated(unsafe)` and produced a "capture of non-Sendable type in a
/// `@Sendable` closure" warning at every use.
public enum SCIMDateFormat {
    /// The format used when writing timestamps.
    private static var output: Date.ISO8601FormatStyle {
        Date.ISO8601FormatStyle(timeZone: .gmt)
    }

    /// Formats accepted when reading timestamps, most specific first.
    private static var inputs: [Date.ISO8601FormatStyle] {
        [
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt),
            Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: .gmt),
            Date.ISO8601FormatStyle(includingFractionalSeconds: true, timeZone: .gmt)
                .timeSeparator(.colon).timeZoneSeparator(.colon),
            Date.ISO8601FormatStyle(includingFractionalSeconds: false, timeZone: .gmt)
                .timeSeparator(.colon).timeZoneSeparator(.colon),
        ]
    }

    /// Serialize a date as an RFC 3339 timestamp.
    public static func string(from date: Date) -> String {
        output.format(date)
    }

    /// Parse an RFC 3339 timestamp, with or without fractional seconds, and
    /// with either a `Z` or numeric UTC offset.
    ///
    /// - Returns: The parsed date, or `nil` if the string is not a valid
    ///   RFC 3339 timestamp.
    public static func date(from string: String) -> Date? {
        for style in inputs {
            if let date = try? style.parse(string) {
                return date
            }
        }
        return nil
    }
}

// MARK: - Coding Strategies

extension JSONEncoder.DateEncodingStrategy {
    /// Encode dates as RFC 3339 timestamps.
    ///
    /// Declared as a computed property rather than a `static let` so it
    /// introduces no shared mutable state — `DateEncodingStrategy` is not
    /// `Sendable`, so a stored global would not be legal under Swift 6.
    public static var scimISO8601: Self {
        .custom { date, encoder in
            var container = encoder.singleValueContainer()
            try container.encode(SCIMDateFormat.string(from: date))
        }
    }
}

extension JSONDecoder.DateDecodingStrategy {
    /// Decode RFC 3339 timestamps, tolerating optional fractional seconds.
    public static var scimISO8601: Self {
        .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            guard let date = SCIMDateFormat.date(from: string) else {
                throw DecodingError.dataCorruptedError(
                    in: container,
                    debugDescription: "'\(string)' is not a valid RFC 3339 timestamp"
                )
            }
            return date
        }
    }
}
