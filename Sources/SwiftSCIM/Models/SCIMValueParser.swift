import Foundation

extension SCIMValue {
    /// Maximum nesting depth accepted when parsing JSON.
    ///
    /// Kept low deliberately. This is a recursive-descent parser, and it does
    /// not always run on the main thread — a request handler on a cooperative
    /// executor gets a much smaller stack (512 KB is typical), where a few
    /// hundred debug-build frames are enough to overflow it and take the
    /// process down. SCIM resources nest a handful of levels at most, so 64
    /// leaves a wide margin over anything legitimate.
    static let maximumParseDepth = 64

    /// Parse JSON bytes directly into a `SCIMValue`.
    ///
    /// `JSONDecoder` cannot be used efficiently here. `SCIMValue` decodes
    /// through a `singleValueContainer`, which offers no way to ask what type
    /// the next value is — so `init(from:)` has to guess, and every wrong guess
    /// constructs and throws a `DecodingError`. Measured over 2,000 resources
    /// that cost 68.8 ms against 3.0 ms for `JSONSerialization`.
    ///
    /// Parsing the bytes directly avoids both the guessing and the
    /// `NSNumber` bridging that made the old `[String: Any]` pipeline
    /// mis-compare booleans in the first place.
    static func parse(_ data: Data) throws(SCIMServerError) -> SCIMValue {
        var parser = JSONValueParser(bytes: ContiguousArray(data))
        let value = try parser.parseValue(depth: 0)
        parser.skipWhitespace()
        guard parser.isAtEnd else {
            throw .internalError(detail: "Trailing bytes after JSON value at offset \(parser.position)")
        }
        return value
    }
}

/// A minimal, allocation-conscious JSON parser producing `SCIMValue`.
private struct JSONValueParser {
    let bytes: ContiguousArray<UInt8>
    var position: Int = 0

    var isAtEnd: Bool { position >= bytes.count }

    mutating func parseValue(depth: Int) throws(SCIMServerError) -> SCIMValue {
        guard depth < SCIMValue.maximumParseDepth else {
            throw .internalError(detail: "JSON nesting exceeds \(SCIMValue.maximumParseDepth)")
        }

        skipWhitespace()
        guard let byte = peek() else {
            throw .internalError(detail: "Unexpected end of JSON input")
        }

        switch byte {
        case UInt8(ascii: "{"): return try parseObject(depth: depth)
        case UInt8(ascii: "["): return try parseArray(depth: depth)
        case UInt8(ascii: "\""): return .string(try parseString())
        case UInt8(ascii: "t"):
            try expect("true")
            return .bool(true)
        case UInt8(ascii: "f"):
            try expect("false")
            return .bool(false)
        case UInt8(ascii: "n"):
            try expect("null")
            return .null
        default:
            return try parseNumber()
        }
    }

    mutating func parseObject(depth: Int) throws(SCIMServerError) -> SCIMValue {
        position += 1 // consume '{'
        var object: [String: SCIMValue] = [:]

        skipWhitespace()
        if peek() == UInt8(ascii: "}") {
            position += 1
            return .object(object)
        }

        while true {
            skipWhitespace()
            guard peek() == UInt8(ascii: "\"") else {
                throw .internalError(detail: "Expected an object key at offset \(position)")
            }
            let key = try parseString()

            skipWhitespace()
            guard peek() == UInt8(ascii: ":") else {
                throw .internalError(detail: "Expected ':' at offset \(position)")
            }
            position += 1

            object[key] = try parseValue(depth: depth + 1)

            skipWhitespace()
            switch peek() {
            case UInt8(ascii: ","):
                position += 1
            case UInt8(ascii: "}"):
                position += 1
                return .object(object)
            default:
                throw .internalError(detail: "Expected ',' or '}' at offset \(position)")
            }
        }
    }

    mutating func parseArray(depth: Int) throws(SCIMServerError) -> SCIMValue {
        position += 1 // consume '['
        var elements: [SCIMValue] = []

        skipWhitespace()
        if peek() == UInt8(ascii: "]") {
            position += 1
            return .array(elements)
        }

        while true {
            elements.append(try parseValue(depth: depth + 1))

            skipWhitespace()
            switch peek() {
            case UInt8(ascii: ","):
                position += 1
            case UInt8(ascii: "]"):
                position += 1
                return .array(elements)
            default:
                throw .internalError(detail: "Expected ',' or ']' at offset \(position)")
            }
        }
    }

    mutating func parseNumber() throws(SCIMServerError) -> SCIMValue {
        let start = position
        var isInteger = true

        if peek() == UInt8(ascii: "-") { position += 1 }

        while let byte = peek() {
            switch byte {
            case UInt8(ascii: "0")...UInt8(ascii: "9"):
                position += 1
            case UInt8(ascii: "."), UInt8(ascii: "e"), UInt8(ascii: "E"),
                 UInt8(ascii: "+"), UInt8(ascii: "-"):
                isInteger = false
                position += 1
            default:
                guard position > start else {
                    throw .internalError(detail: "Invalid JSON value at offset \(start)")
                }
                return try makeNumber(bytes[start..<position], isInteger: isInteger)
            }
        }

        guard position > start else {
            throw .internalError(detail: "Invalid JSON value at offset \(start)")
        }
        return try makeNumber(bytes[start..<position], isInteger: isInteger)
    }

    private func makeNumber(
        _ slice: ArraySlice<UInt8>,
        isInteger: Bool
    ) throws(SCIMServerError) -> SCIMValue {
        let text = String(decoding: slice, as: UTF8.self)
        if isInteger, let int = Int(text) {
            return .int(int)
        }
        guard let double = Double(text) else {
            throw .internalError(detail: "Invalid JSON number '\(text)'")
        }
        return .double(double)
    }

    mutating func parseString() throws(SCIMServerError) -> String {
        position += 1 // consume opening quote
        let start = position

        // Fast path: scan for the closing quote and decode in one go when the
        // string contains no escapes, which is the overwhelmingly common case.
        while let byte = peek() {
            if byte == UInt8(ascii: "\"") {
                let text = String(decoding: bytes[start..<position], as: UTF8.self)
                position += 1
                return text
            }
            if byte == UInt8(ascii: "\\") {
                return try parseEscapedString(from: start)
            }
            position += 1
        }

        throw .internalError(detail: "Unterminated JSON string at offset \(start)")
    }

    /// Slow path for strings containing escape sequences.
    private mutating func parseEscapedString(from start: Int) throws(SCIMServerError) -> String {
        var literal = Array(bytes[start..<position])

        while let byte = peek() {
            if byte == UInt8(ascii: "\"") {
                position += 1
                return String(decoding: literal, as: UTF8.self)
            }

            guard byte == UInt8(ascii: "\\") else {
                literal.append(byte)
                position += 1
                continue
            }

            position += 1
            guard let escape = peek() else { break }
            position += 1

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
                let scalar = try parseUnicodeEscape()
                literal.append(contentsOf: Array(String(scalar).utf8))
            default:
                throw .internalError(detail: "Invalid escape sequence in JSON string")
            }
        }

        throw .internalError(detail: "Unterminated JSON string at offset \(start)")
    }

    private mutating func parseUnicodeEscape() throws(SCIMServerError) -> Unicode.Scalar {
        let high = try parseHexQuad()

        if high >= 0xD800, high <= 0xDBFF,
           peek() == UInt8(ascii: "\\"), peek(offset: 1) == UInt8(ascii: "u") {
            let mark = position
            position += 2
            let low = try parseHexQuad()
            if low >= 0xDC00, low <= 0xDFFF {
                let combined = 0x10000 + ((high - 0xD800) << 10) + (low - 0xDC00)
                guard let scalar = Unicode.Scalar(combined) else {
                    throw .internalError(detail: "Invalid surrogate pair in JSON string")
                }
                return scalar
            }
            position = mark
        }

        guard let scalar = Unicode.Scalar(high) else {
            throw .internalError(detail: "Invalid \\u escape in JSON string")
        }
        return scalar
    }

    private mutating func parseHexQuad() throws(SCIMServerError) -> UInt32 {
        var value: UInt32 = 0
        for _ in 0..<4 {
            guard let byte = peek(), let digit = Self.hexDigit(byte) else {
                throw .internalError(detail: "Malformed \\u escape at offset \(position)")
            }
            value = value << 4 | UInt32(digit)
            position += 1
        }
        return value
    }

    // MARK: Primitives

    func peek(offset: Int = 0) -> UInt8? {
        let index = position + offset
        guard index < bytes.count else { return nil }
        return bytes[index]
    }

    mutating func skipWhitespace() {
        while let byte = peek(),
              byte == 0x20 || byte == 0x09 || byte == 0x0A || byte == 0x0D {
            position += 1
        }
    }

    mutating func expect(_ literal: StaticString) throws(SCIMServerError) {
        let count = literal.utf8CodeUnitCount
        let expected = literal.utf8Start
        for index in 0..<count {
            guard peek(offset: index) == expected[index] else {
                throw .internalError(detail: "Invalid JSON literal at offset \(position)")
            }
        }
        position += count
    }

    static func hexDigit(_ byte: UInt8) -> UInt8? {
        switch byte {
        case UInt8(ascii: "0")...UInt8(ascii: "9"): return byte - UInt8(ascii: "0")
        case UInt8(ascii: "a")...UInt8(ascii: "f"): return byte - UInt8(ascii: "a") + 10
        case UInt8(ascii: "A")...UInt8(ascii: "F"): return byte - UInt8(ascii: "A") + 10
        default: return nil
        }
    }
}
