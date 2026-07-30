import Foundation

/// SCIM filter expression
public struct SCIMFilter: Sendable, Hashable {
    public let expression: String

    public init(_ expression: String) {
        self.expression = expression
    }
}

/// SCIM filter operators
public enum SCIMFilterOperator: String, CaseIterable, Sendable, Hashable {
    case equal = "eq"
    case notEqual = "ne"
    case contains = "co"
    case startsWith = "sw"
    case endsWith = "ew"
    case present = "pr"
    case greaterThan = "gt"
    case greaterThanOrEqual = "ge"
    case lessThan = "lt"
    case lessThanOrEqual = "le"
}

/// SCIM logical operators
public enum SCIMLogicalOperator: String, Sendable, Hashable {
    case and
    case or
    case not
}

/// A literal on the right-hand side of a SCIM comparison.
///
/// RFC 7644 §3.4.2.2 defines comparison values as JSON literals: quoted
/// strings, bare `true`/`false`, bare numbers, and `null`. Modelling that
/// directly — rather than flattening everything to `String` — is what lets the
/// evaluator compare a JSON boolean against a filter boolean instead of
/// stringifying both and hoping they match.
public enum SCIMComparisonValue: Sendable, Hashable {
    case string(String)
    case bool(Bool)
    case int(Int)
    case double(Double)
    case null

    /// The literal as it appears in a filter string.
    ///
    /// String literals are escaped. Without this, any user-controlled value
    /// containing a quote could terminate the literal early and append
    /// arbitrary filter syntax.
    public var literal: String {
        switch self {
        case .string(let value): return "\"\(Self.escape(value))\""
        case .bool(let value): return value ? "true" : "false"
        case .int(let value): return String(value)
        case .double(let value): return String(value)
        case .null: return "null"
        }
    }

    /// Escape a string for inclusion in a JSON string literal (RFC 8259 §7).
    static func escape(_ value: String) -> String {
        var result = ""
        result.reserveCapacity(value.count)
        for character in value.unicodeScalars {
            switch character {
            case "\"": result += "\\\""
            case "\\": result += "\\\\"
            case "\u{08}": result += "\\b"
            case "\u{0C}": result += "\\f"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            default:
                if character.value < 0x20 {
                    result += String(format: "\\u%04x", character.value)
                } else {
                    result.unicodeScalars.append(character)
                }
            }
        }
        return result
    }
}

/// Result builder for constructing SCIM filters
@resultBuilder
public struct SCIMFilterBuilder {
    public static func buildBlock(_ components: SCIMFilterExpression...) -> SCIMFilterExpression {
        buildArray(components)
    }

    public static func buildOptional(_ component: SCIMFilterExpression?) -> SCIMFilterExpression {
        component ?? .empty
    }

    public static func buildEither(first component: SCIMFilterExpression) -> SCIMFilterExpression {
        component
    }

    public static func buildEither(second component: SCIMFilterExpression) -> SCIMFilterExpression {
        component
    }

    public static func buildArray(_ components: [SCIMFilterExpression]) -> SCIMFilterExpression {
        guard let first = components.first else { return .empty }
        return components.dropFirst().reduce(first) { result, expression in
            SCIMFilterExpression.logical(.and, result, expression)
        }
    }
}

/// SCIM filter expression
public indirect enum SCIMFilterExpression: Sendable, Hashable {
    case empty
    case attribute(String, SCIMFilterOperator, SCIMComparisonValue)
    case present(String)
    case logical(SCIMLogicalOperator, SCIMFilterExpression, SCIMFilterExpression)
    case not(SCIMFilterExpression)
    case group(SCIMFilterExpression)

    public var stringValue: String {
        switch self {
        case .empty:
            return ""
        case .attribute(let attribute, let op, let value):
            return "\(attribute) \(op.rawValue) \(value.literal)"
        case .present(let attribute):
            return "\(attribute) pr"
        case .logical(let op, let left, let right):
            let leftStr = left.stringValue
            let rightStr = right.stringValue
            guard !leftStr.isEmpty && !rightStr.isEmpty else {
                return leftStr.isEmpty ? rightStr : leftStr
            }
            return "(\(leftStr) \(op.rawValue) \(rightStr))"
        case .not(let expression):
            return "not (\(expression.stringValue))"
        case .group(let expression):
            return "(\(expression.stringValue))"
        }
    }
}

/// DSL for building SCIM filters
public struct SCIMFilterDSL {
    public static func filter(@SCIMFilterBuilder _ content: () -> SCIMFilterExpression) -> SCIMFilter {
        SCIMFilter(content().stringValue)
    }

    // MARK: Comparisons

    /// Attribute equals value
    public static func eq(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .equal, .string(value))
    }

    /// Attribute equals a boolean value
    public static func eq(_ attribute: String, _ value: Bool) -> SCIMFilterExpression {
        .attribute(attribute, .equal, .bool(value))
    }

    /// Attribute equals an integer value
    public static func eq(_ attribute: String, _ value: Int) -> SCIMFilterExpression {
        .attribute(attribute, .equal, .int(value))
    }

    /// Attribute equals a floating-point value
    public static func eq(_ attribute: String, _ value: Double) -> SCIMFilterExpression {
        .attribute(attribute, .equal, .double(value))
    }

    /// Attribute not equals value
    public static func ne(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .notEqual, .string(value))
    }

    /// Attribute not equals a boolean value
    public static func ne(_ attribute: String, _ value: Bool) -> SCIMFilterExpression {
        .attribute(attribute, .notEqual, .bool(value))
    }

    /// Attribute contains value
    public static func co(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .contains, .string(value))
    }

    /// Attribute starts with value
    public static func sw(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .startsWith, .string(value))
    }

    /// Attribute ends with value
    public static func ew(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .endsWith, .string(value))
    }

    /// Attribute is present
    public static func pr(_ attribute: String) -> SCIMFilterExpression {
        .present(attribute)
    }

    /// Attribute greater than value
    public static func gt(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .greaterThan, .string(value))
    }

    /// Attribute greater than a numeric value
    public static func gt(_ attribute: String, _ value: Int) -> SCIMFilterExpression {
        .attribute(attribute, .greaterThan, .int(value))
    }

    /// Attribute greater than or equal to value
    public static func ge(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .greaterThanOrEqual, .string(value))
    }

    /// Attribute greater than or equal to a numeric value
    public static func ge(_ attribute: String, _ value: Int) -> SCIMFilterExpression {
        .attribute(attribute, .greaterThanOrEqual, .int(value))
    }

    /// Attribute less than value
    public static func lt(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .lessThan, .string(value))
    }

    /// Attribute less than a numeric value
    public static func lt(_ attribute: String, _ value: Int) -> SCIMFilterExpression {
        .attribute(attribute, .lessThan, .int(value))
    }

    /// Attribute less than or equal to value
    public static func le(_ attribute: String, _ value: String) -> SCIMFilterExpression {
        .attribute(attribute, .lessThanOrEqual, .string(value))
    }

    /// Attribute less than or equal to a numeric value
    public static func le(_ attribute: String, _ value: Int) -> SCIMFilterExpression {
        .attribute(attribute, .lessThanOrEqual, .int(value))
    }

    // MARK: Composition

    /// Logical AND
    public static func and(_ left: SCIMFilterExpression, _ right: SCIMFilterExpression) -> SCIMFilterExpression {
        .logical(.and, left, right)
    }

    /// Logical OR
    public static func or(_ left: SCIMFilterExpression, _ right: SCIMFilterExpression) -> SCIMFilterExpression {
        .logical(.or, left, right)
    }

    /// Logical NOT
    public static func not(_ expression: SCIMFilterExpression) -> SCIMFilterExpression {
        .not(expression)
    }

    /// Group expression
    public static func group(_ expression: SCIMFilterExpression) -> SCIMFilterExpression {
        .group(expression)
    }
}

/// Query parameters for SCIM requests
public struct SCIMQueryParameters: Sendable, Hashable {
    public let filter: SCIMFilter?
    public let attributes: [String]?
    public let excludedAttributes: [String]?
    public let sortBy: String?
    public let sortOrder: SortOrder?
    public let startIndex: Int?
    public let count: Int?

    public enum SortOrder: String, Sendable, Hashable {
        case ascending
        case descending
    }

    public init(
        filter: SCIMFilter? = nil,
        attributes: [String]? = nil,
        excludedAttributes: [String]? = nil,
        sortBy: String? = nil,
        sortOrder: SortOrder? = nil,
        startIndex: Int? = nil,
        count: Int? = nil
    ) {
        self.filter = filter
        self.attributes = attributes
        self.excludedAttributes = excludedAttributes
        self.sortBy = sortBy
        self.sortOrder = sortOrder
        self.startIndex = startIndex
        self.count = count
    }

    /// Convert to URL query items
    public var queryItems: [URLQueryItem] {
        var items: [URLQueryItem] = []

        if let filter = filter {
            items.append(URLQueryItem(name: "filter", value: filter.expression))
        }

        if let attributes = attributes {
            items.append(URLQueryItem(name: "attributes", value: attributes.joined(separator: ",")))
        }

        if let excludedAttributes = excludedAttributes {
            items.append(URLQueryItem(name: "excludedAttributes", value: excludedAttributes.joined(separator: ",")))
        }

        if let sortBy = sortBy {
            items.append(URLQueryItem(name: "sortBy", value: sortBy))
        }

        if let sortOrder = sortOrder {
            items.append(URLQueryItem(name: "sortOrder", value: sortOrder.rawValue))
        }

        if let startIndex = startIndex {
            items.append(URLQueryItem(name: "startIndex", value: String(startIndex)))
        }

        if let count = count {
            items.append(URLQueryItem(name: "count", value: String(count)))
        }

        return items
    }
}
