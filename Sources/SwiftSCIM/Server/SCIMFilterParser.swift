import Foundation

/// Parses SCIM filter strings into filter expressions (RFC 7644 Section 3.4.2.2)
///
/// SCIM filter syntax supports:
/// - Attribute operators: eq, ne, co, sw, ew, gt, ge, lt, le, pr
/// - Logical operators: and, or, not
/// - Grouping with parentheses
/// - Value path filtering: `emails[type eq "work"]`
///
/// Example filters:
/// - `userName eq "john"`
/// - `name.familyName co "son"`
/// - `emails[type eq "work"].value ew "@example.com"`
/// - `active eq true and emails pr`
/// - `not (userName eq "admin")`
///
/// Operator precedence follows the grammar in RFC 7644: `not` binds tightest,
/// then `and`, then `or`. So `a or b and c` parses as `a or (b and c)`.
public struct SCIMFilterParser {
    /// Maximum nesting depth for grouped expressions.
    ///
    /// Recursive descent over untrusted input needs a bound: a filter string of
    /// a few thousand open parentheses would otherwise exhaust the stack and
    /// terminate the process rather than returning an error.
    public static let maximumDepth = 64

    /// Parse a filter string into an expression
    /// - Parameter filterString: The SCIM filter string
    /// - Returns: Parsed filter expression
    /// - Throws: `SCIMServerError.invalidFilter` if the filter is malformed
    public static func parse(_ filterString: String) throws(SCIMServerError) -> SCIMFilterExpression {
        var parser = FilterParser(input: filterString)
        parser.skipWhitespace()
        guard !parser.isAtEnd else { return .empty }

        let expression = try parser.parseOr(depth: 0)

        parser.skipWhitespace()
        guard parser.isAtEnd else {
            throw .invalidFilter(detail: "Unexpected trailing input in filter at offset \(parser.position)")
        }
        return expression
    }
}

// MARK: - Parser Implementation

/// A recursive-descent parser operating over UTF-8 bytes.
///
/// SCIM filter syntax is ASCII, and every delimiter the scanner looks for is an
/// ASCII byte — which never occurs inside a multi-byte UTF-8 sequence — so
/// byte-level scanning is safe for non-ASCII attribute values. Working on bytes
/// avoids the grapheme-breaking and per-character `String` allocations that
/// dominated the previous `Character`-based implementation.
private struct FilterParser {
    private let bytes: ContiguousArray<UInt8>
    private(set) var position: Int

    init(input: String) {
        self.bytes = ContiguousArray(input.utf8)
        self.position = 0
    }

    var isAtEnd: Bool { position >= bytes.count }

    // MARK: Grammar

    /// orExp = andExp *( "or" andExp )
    mutating func parseOr(depth: Int) throws(SCIMServerError) -> SCIMFilterExpression {
        var left = try parseAnd(depth: depth)
        while true {
            skipWhitespace()
            guard matchKeyword("or") else { break }
            let right = try parseAnd(depth: depth)
            left = .logical(.or, left, right)
        }
        return left
    }

    /// andExp = notExp *( "and" notExp )
    ///
    /// Sitting between `or` and the primaries is what gives `and` its higher
    /// precedence. The previous implementation matched both operators in a
    /// single flat loop, which made `a or b and c` parse as `(a or b) and c`.
    mutating func parseAnd(depth: Int) throws(SCIMServerError) -> SCIMFilterExpression {
        var left = try parseNot(depth: depth)
        while true {
            skipWhitespace()
            guard matchKeyword("and") else { break }
            let right = try parseNot(depth: depth)
            left = .logical(.and, left, right)
        }
        return left
    }

    /// notExp = [ "not" ] primary
    mutating func parseNot(depth: Int) throws(SCIMServerError) -> SCIMFilterExpression {
        skipWhitespace()
        if matchKeyword("not") {
            return .not(try parsePrimary(depth: depth))
        }
        return try parsePrimary(depth: depth)
    }

    /// primary = "(" orExp ")" / attrExp
    mutating func parsePrimary(depth: Int) throws(SCIMServerError) -> SCIMFilterExpression {
        guard depth < SCIMFilterParser.maximumDepth else {
            throw .invalidFilter(
                detail: "Filter nesting exceeds the maximum depth of \(SCIMFilterParser.maximumDepth)"
            )
        }

        skipWhitespace()

        if peek() == UInt8(ascii: "(") {
            advance()
            let expression = try parseOr(depth: depth + 1)
            skipWhitespace()
            guard peek() == UInt8(ascii: ")") else {
                throw .invalidFilter(detail: "Expected ')' in filter at offset \(position)")
            }
            advance()
            return .group(expression)
        }

        return try parseAttributeExpression()
    }

    /// attrExp = attrPath "pr" / attrPath compareOp compValue
    mutating func parseAttributeExpression() throws(SCIMServerError) -> SCIMFilterExpression {
        skipWhitespace()
        let attributePath = try parseAttributePath()
        skipWhitespace()

        if matchKeyword("pr") {
            return .present(attributePath)
        }

        guard let op = matchOperator() else {
            throw .invalidFilter(detail: "Expected an operator after attribute '\(attributePath)'")
        }

        skipWhitespace()
        let value = try parseComparisonValue()
        return .attribute(attributePath, op, value)
    }

    mutating func parseAttributePath() throws(SCIMServerError) -> String {
        let start = position
        var path = ""

        while let byte = peek() {
            if Self.isAttributeByte(byte) {
                advance()
            } else if byte == UInt8(ascii: "[") {
                // A value-path filter, captured verbatim for the evaluator to
                // parse: emails[type eq "work"].value
                path += Self.string(bytes[start..<position])
                path += try parseBracketedFilter()
                return path + (try parseAttributePathTail())
            } else {
                break
            }
        }

        path += Self.string(bytes[start..<position])
        guard !path.isEmpty else {
            throw .invalidFilter(detail: "Expected an attribute path at offset \(position)")
        }
        return path
    }

    /// Consume `[ ... ]`, honouring nesting and quoted strings.
    mutating func parseBracketedFilter() throws(SCIMServerError) -> String {
        let start = position
        advance() // consume '['
        var depth = 1

        while let byte = peek() {
            if byte == UInt8(ascii: "\"") {
                // Skip the string wholesale so a bracket inside a quoted value
                // cannot unbalance the count.
                try skipQuotedString()
                continue
            }
            advance()
            if byte == UInt8(ascii: "[") {
                depth += 1
            } else if byte == UInt8(ascii: "]") {
                depth -= 1
                if depth == 0 {
                    return Self.string(bytes[start..<position])
                }
            }
        }

        throw .invalidFilter(detail: "Unmatched '[' in filter at offset \(start)")
    }

    /// Consume any `.subAttribute` chain following a value-path filter.
    mutating func parseAttributePathTail() throws(SCIMServerError) -> String {
        let start = position
        while let byte = peek(), Self.isAttributeByte(byte) {
            advance()
        }
        return Self.string(bytes[start..<position])
    }

    mutating func parseComparisonValue() throws(SCIMServerError) -> SCIMComparisonValue {
        skipWhitespace()

        guard let first = peek() else {
            throw .invalidFilter(detail: "Expected a comparison value at offset \(position)")
        }

        if first == UInt8(ascii: "\"") {
            return .string(try parseQuotedString())
        }

        // Bare token: true / false / null / number. Anything else is accepted
        // as an unquoted string for tolerance of non-conforming clients.
        let start = position
        while let byte = peek(),
              !Self.isWhitespace(byte),
              byte != UInt8(ascii: ")"),
              byte != UInt8(ascii: "]") {
            advance()
        }

        let token = Self.string(bytes[start..<position])
        guard !token.isEmpty else {
            throw .invalidFilter(detail: "Expected a comparison value at offset \(position)")
        }

        switch token.lowercased() {
        case "true": return .bool(true)
        case "false": return .bool(false)
        case "null": return .null
        default: break
        }

        if let int = Int(token) { return .int(int) }
        if let double = Double(token) { return .double(double) }
        return .string(token)
    }

    // MARK: String Scanning

    mutating func skipQuotedString() throws(SCIMServerError) {
        _ = try parseQuotedString()
    }

    mutating func parseQuotedString() throws(SCIMServerError) -> String {
        let openedAt = position
        advance() // consume opening quote

        var scalars = String.UnicodeScalarView()
        var literal = [UInt8]()

        func flushLiteral() {
            guard !literal.isEmpty else { return }
            scalars.append(contentsOf: String(decoding: literal, as: UTF8.self).unicodeScalars)
            literal.removeAll(keepingCapacity: true)
        }

        while let byte = peek() {
            if byte == UInt8(ascii: "\"") {
                advance()
                flushLiteral()
                return String(scalars)
            }

            if byte == UInt8(ascii: "\\") {
                advance()
                guard let escape = peek() else { break }
                advance()
                switch escape {
                case UInt8(ascii: "\""): literal.append(UInt8(ascii: "\""))
                case UInt8(ascii: "\\"): literal.append(UInt8(ascii: "\\"))
                case UInt8(ascii: "/"): literal.append(UInt8(ascii: "/"))
                case UInt8(ascii: "b"): literal.append(0x08)
                case UInt8(ascii: "f"): literal.append(0x0C)
                case UInt8(ascii: "n"): literal.append(0x0A)
                case UInt8(ascii: "r"): literal.append(0x0D)
                case UInt8(ascii: "t"): literal.append(0x09)
                case UInt8(ascii: "u"):
                    flushLiteral()
                    scalars.append(try parseUnicodeEscape())
                default:
                    // Unknown escape: preserve both bytes rather than silently
                    // dropping the backslash, which is what the previous
                    // implementation did (turning "\n" into a literal "n").
                    literal.append(UInt8(ascii: "\\"))
                    literal.append(escape)
                }
                continue
            }

            literal.append(byte)
            advance()
        }

        throw .invalidFilter(detail: "Unterminated string in filter at offset \(openedAt)")
    }

    /// Parse the four hex digits of a `\u` escape, combining surrogate pairs.
    mutating func parseUnicodeEscape() throws(SCIMServerError) -> Unicode.Scalar {
        let high = try parseHexQuad()

        if high >= 0xD800 && high <= 0xDBFF,
           peek() == UInt8(ascii: "\\"),
           peek(offset: 1) == UInt8(ascii: "u") {
            let mark = position
            advance()
            advance()
            let low = try parseHexQuad()
            if low >= 0xDC00 && low <= 0xDFFF {
                let combined = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                guard let scalar = Unicode.Scalar(combined) else {
                    throw .invalidFilter(detail: "Invalid surrogate pair in filter")
                }
                return scalar
            }
            position = mark
        }

        guard let scalar = Unicode.Scalar(high) else {
            throw .invalidFilter(detail: "Invalid \\u escape in filter")
        }
        return scalar
    }

    mutating func parseHexQuad() throws(SCIMServerError) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = peek(), let digit = Self.hexDigit(byte) else {
                throw .invalidFilter(detail: "Malformed \\u escape in filter at offset \(position)")
            }
            value = value << 4 | UInt32(digit)
            advance()
        }
        return value
    }

    // MARK: Primitives

    func peek(offset: Int = 0) -> UInt8? {
        let index = position + offset
        guard index < bytes.count else { return nil }
        return bytes[index]
    }

    mutating func advance() {
        if position < bytes.count { position += 1 }
    }

    mutating func skipWhitespace() {
        while let byte = peek(), Self.isWhitespace(byte) {
            position += 1
        }
    }

    /// Match a lowercase ASCII keyword, case-insensitively, ensuring it is not
    /// merely the prefix of a longer identifier (so `notes` is not read as `not`).
    ///
    /// Reads the literal's bytes directly. The previous implementation compared
    /// `Character.lowercased() == Character.lowercased()`, allocating two
    /// `String`s for every character of every keyword attempt.
    mutating func matchKeyword(_ keyword: StaticString) -> Bool {
        let count = keyword.utf8CodeUnitCount
        let expected = keyword.utf8Start

        var index = 0
        while index < count {
            guard let byte = peek(offset: index), byte | 0x20 == expected[index] else {
                return false
            }
            index += 1
        }

        if let next = peek(offset: count), Self.isAttributeByte(next) {
            return false
        }

        position += count
        return true
    }

    /// Match a two-letter comparison operator.
    ///
    /// Every SCIM comparison operator is exactly two ASCII letters, so this is
    /// a direct byte comparison — no `allCases` array and no per-operator
    /// `String` allocation.
    mutating func matchOperator() -> SCIMFilterOperator? {
        guard let first = peek(), let second = peek(offset: 1) else { return nil }
        if let next = peek(offset: 2), Self.isAttributeByte(next) { return nil }

        let matched: SCIMFilterOperator?
        switch (first | 0x20, second | 0x20) {
        case (UInt8(ascii: "e"), UInt8(ascii: "q")): matched = .equal
        case (UInt8(ascii: "n"), UInt8(ascii: "e")): matched = .notEqual
        case (UInt8(ascii: "c"), UInt8(ascii: "o")): matched = .contains
        case (UInt8(ascii: "s"), UInt8(ascii: "w")): matched = .startsWith
        case (UInt8(ascii: "e"), UInt8(ascii: "w")): matched = .endsWith
        case (UInt8(ascii: "g"), UInt8(ascii: "t")): matched = .greaterThan
        case (UInt8(ascii: "g"), UInt8(ascii: "e")): matched = .greaterThanOrEqual
        case (UInt8(ascii: "l"), UInt8(ascii: "t")): matched = .lessThan
        case (UInt8(ascii: "l"), UInt8(ascii: "e")): matched = .lessThanOrEqual
        default: matched = nil
        }

        if matched != nil { position += 2 }
        return matched
    }

    // MARK: Byte Classification

    static func isWhitespace(_ byte: UInt8) -> Bool {
        byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D
    }

    /// Bytes that may appear in an attribute path.
    ///
    /// RFC 7643 §7 permits `-` in attribute names (`costCenter`, `cost-center`),
    /// and schema URN prefixes need `:` and `.`. Omitting `-` previously made
    /// any hyphenated attribute unparseable.
    static func isAttributeByte(_ byte: UInt8) -> Bool {
        switch byte {
        case UInt8(ascii: "a")...UInt8(ascii: "z"),
             UInt8(ascii: "A")...UInt8(ascii: "Z"),
             UInt8(ascii: "0")...UInt8(ascii: "9"):
            return true
        case UInt8(ascii: "."), UInt8(ascii: "_"), UInt8(ascii: ":"),
             UInt8(ascii: "$"), UInt8(ascii: "-"):
            return true
        default:
            return byte >= 0x80 // permit non-ASCII attribute names
        }
    }

    static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }

    static func string(_ slice: ArraySlice<UInt8>) -> String {
        String(decoding: slice, as: UTF8.self)
    }
}
