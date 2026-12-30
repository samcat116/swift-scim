import Foundation

/// Compares versions from `If-Match` and `If-None-Match` headers (RFC 7644 Section 3.14)
enum SCIMETag {
    /// Whether a header names this version. `*` stands for any.
    ///
    /// SCIM versions are weak, so `W/"1"` and `"1"` are the same (RFC 9110 Section 8.8.3.2).
    static func matches(_ header: String, version: String?) -> Bool {
        let tags = split(header)
        if tags.contains("*") { return true }
        guard let version else { return false }
        return tags.contains { opaque($0) == opaque(version) }
    }

    /// Splits a header at the commas that aren't inside of a quoted version.
    private static func split(_ header: String) -> [String] {
        var tags: [String] = [""]
        var inQuotes = false
        for character in header {
            if character == "\"" { inQuotes.toggle() }
            if character == ",", !inQuotes {
                tags.append("")
            } else {
                tags[tags.count - 1].append(character)
            }
        }
        return tags.map { $0.trimmingCharacters(in: .whitespaces) }
    }

    private static func opaque(_ tag: String) -> Substring {
        var tag = tag[...]
        if tag.hasPrefix("W/") { tag = tag.dropFirst(2) }
        if tag.count >= 2, tag.hasPrefix("\""), tag.hasSuffix("\"") { tag = tag.dropFirst().dropLast() }
        return tag
    }
}
