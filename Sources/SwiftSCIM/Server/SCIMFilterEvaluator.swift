import Foundation

/// Evaluates SCIM filter expressions against resources (RFC 7644 Section 3.4.2.2)
///
/// Supports all SCIM filter operators:
/// - eq: equal (case-insensitive for strings)
/// - ne: not equal
/// - co: contains
/// - sw: starts with
/// - ew: ends with
/// - gt: greater than
/// - ge: greater than or equal
/// - lt: less than
/// - le: less than or equal
/// - pr: present (has a non-empty value)
///
/// Example:
/// ```swift
/// let filter = try SCIMFilterParser.parse("userName eq \"john\" and active eq true")
/// let matches = try SCIMFilterEvaluator.evaluate(filter, against: user)
/// ```
public struct SCIMFilterEvaluator {
    /// Evaluate a filter against a resource
    /// - Parameters:
    ///   - filter: The filter expression
    ///   - resource: The resource to evaluate
    /// - Returns: true if the resource matches the filter
    public static func evaluate<R: SCIMResource>(
        _ filter: SCIMFilterExpression,
        against resource: R
    ) throws(SCIMServerError) -> Bool {
        try evaluate(filter, against: SCIMValue(encoding: resource))
    }

    /// Evaluate a filter against an already-converted resource
    public static func evaluate(
        _ filter: SCIMFilterExpression,
        against value: SCIMValue
    ) throws(SCIMServerError) -> Bool {
        try Compiled(filter).evaluate(against: value)
    }

    /// Filter a collection of resources
    /// - Parameters:
    ///   - resources: The resources to filter
    ///   - filter: The filter expression
    /// - Returns: Resources matching the filter
    ///
    /// The filter is compiled once for the whole collection: dotted paths are
    /// split and any value-path sub-filter (`emails[type eq "work"]`) is parsed
    /// a single time rather than once per resource.
    public static func filter<R: SCIMResource>(
        _ resources: [R],
        with filter: SCIMFilterExpression
    ) throws(SCIMServerError) -> [R] {
        let compiled = try Compiled(filter)
        var matches: [R] = []
        matches.reserveCapacity(resources.count)
        for resource in resources {
            if try compiled.evaluate(against: SCIMValue(encoding: resource)) {
                matches.append(resource)
            }
        }
        return matches
    }
}

// MARK: - Compiled Expression

/// A filter expression with all per-resource-invariant work hoisted out.
private indirect enum Compiled {
    case constant(Bool)
    case compare(path: [String], op: SCIMFilterOperator, value: SCIMComparisonValue)
    case present(path: [String])
    /// `emails[type eq "work"].value ew "@x.com"` — `remainder` may be empty,
    /// in which case matching the sub-filter alone satisfies the expression.
    case valuePath(attribute: String, inner: Compiled, remainder: [String], test: ValueTest?)
    case and(Compiled, Compiled)
    case or(Compiled, Compiled)
    case not(Compiled)

    struct ValueTest {
        let op: SCIMFilterOperator
        let value: SCIMComparisonValue
    }

    init(_ expression: SCIMFilterExpression) throws(SCIMServerError) {
        switch expression {
        case .empty:
            self = .constant(true)

        case .group(let inner):
            self = try Compiled(inner)

        case .not(let inner):
            self = .not(try Compiled(inner))

        case .logical(let op, let left, let right):
            switch op {
            case .and: self = .and(try Compiled(left), try Compiled(right))
            case .or: self = .or(try Compiled(left), try Compiled(right))
            case .not: self = .not(try Compiled(left))
            }

        case .present(let path):
            if let valuePath = try Compiled.parseValuePath(path, test: nil) {
                self = valuePath
            } else {
                self = .present(path: Compiled.split(path))
            }

        case .attribute(let path, let op, let value):
            let test = ValueTest(op: op, value: value)
            if let valuePath = try Compiled.parseValuePath(path, test: test) {
                self = valuePath
            } else {
                self = .compare(path: Compiled.split(path), op: op, value: value)
            }
        }
    }

    /// Split `emails[type eq "work"].value` into its parts, compiling the
    /// bracketed sub-filter once.
    private static func parseValuePath(
        _ path: String,
        test: ValueTest?
    ) throws(SCIMServerError) -> Compiled? {
        guard let open = path.firstIndex(of: "["), let close = path.lastIndex(of: "]") else {
            return nil
        }
        guard open < close else {
            throw .invalidFilter(detail: "Malformed value path: \(path)")
        }

        let attribute = String(path[path.startIndex..<open])
        let subFilter = String(path[path.index(after: open)..<close])
        let remainder = path[path.index(after: close)...]
            .trimmingCharacters(in: CharacterSet(charactersIn: "."))

        let inner = try Compiled(try SCIMFilterParser.parse(subFilter))
        return .valuePath(
            attribute: attribute,
            inner: inner,
            remainder: remainder.isEmpty ? [] : split(remainder),
            test: test
        )
    }

    private static func split(_ path: String) -> [String] {
        path.split(separator: ".").map(String.init)
    }

    // MARK: Evaluation

    func evaluate(against value: SCIMValue) throws(SCIMServerError) -> Bool {
        switch self {
        case .constant(let result):
            return result

        case .and(let left, let right):
            guard try left.evaluate(against: value) else { return false }
            return try right.evaluate(against: value)

        case .or(let left, let right):
            if try left.evaluate(against: value) { return true }
            return try right.evaluate(against: value)

        case .not(let inner):
            return try !inner.evaluate(against: value)

        case .present(let path):
            return SCIMComparison.isPresent(Compiled.navigate(path, in: value))

        case .compare(let path, let op, let literal):
            return SCIMComparison.matches(Compiled.navigate(path, in: value), op: op, literal: literal)

        case .valuePath(let attribute, let inner, let remainder, let test):
            guard let elements = value[attribute]?.arrayValue else { return false }
            for element in elements {
                guard try inner.evaluate(against: element) else { continue }
                guard let test else { return true }
                let target = remainder.isEmpty ? element : Compiled.navigate(remainder, in: element)
                if SCIMComparison.matches(target, op: test.op, literal: test.value) {
                    return true
                }
            }
            return false
        }
    }

    /// Walk a pre-split dotted path.
    ///
    /// A path crossing a multi-valued attribute (`emails.value`) collects the
    /// sub-attribute from every element, so the comparison then matches if any
    /// of them does.
    private static func navigate(_ path: [String], in value: SCIMValue) -> SCIMValue? {
        var current = value
        for component in path {
            if let elements = current.arrayValue {
                let collected = elements.compactMap { $0[component] }
                guard !collected.isEmpty else { return nil }
                current = .array(collected)
            } else if let next = current[component] {
                current = next
            } else {
                return nil
            }
        }
        return current
    }
}

// MARK: - Comparison Semantics

/// Comparison rules for SCIM filter operators.
///
/// Operating on `SCIMValue` rather than `Any` is what makes these correct.
/// Under the previous `JSONSerialization`-based pipeline every JSON scalar
/// arrived as `NSNumber`, which satisfies `as? Double` even when it holds a
/// boolean — so `true` stringified to `"1.0"` and `active eq true` matched
/// nothing. Here the cases are disjoint and checked exhaustively.
enum SCIMComparison {
    /// RFC 7644: `pr` matches when the attribute has a non-empty, non-null value.
    static func isPresent(_ value: SCIMValue?) -> Bool {
        switch value {
        case .none, .null:
            return false
        case .string(let string):
            return !string.isEmpty
        case .array(let elements):
            return !elements.isEmpty
        case .object(let object):
            return !object.isEmpty
        default:
            return true
        }
    }

    static func matches(_ value: SCIMValue?, op: SCIMFilterOperator, literal: SCIMComparisonValue) -> Bool {
        guard let value else { return false }

        // Multi-valued attributes match if any element matches.
        if case .array(let elements) = value {
            return elements.contains { matches($0, op: op, literal: literal) }
        }

        // A complex multi-valued entry is compared on its `value` sub-attribute.
        if case .object(let object) = value {
            guard let inner = object["value"] else { return false }
            return matches(inner, op: op, literal: literal)
        }

        switch op {
        case .equal:
            return isEqual(value, literal)
        case .notEqual:
            return !isEqual(value, literal)
        case .contains:
            return compareText(value, literal) { $0.contains($1) }
        case .startsWith:
            return compareText(value, literal) { $0.hasPrefix($1) }
        case .endsWith:
            return compareText(value, literal) { $0.hasSuffix($1) }
        case .greaterThan:
            return order(value, literal) == .orderedDescending
        case .greaterThanOrEqual:
            let result = order(value, literal)
            return result == .orderedDescending || result == .orderedSame
        case .lessThan:
            return order(value, literal) == .orderedAscending
        case .lessThanOrEqual:
            let result = order(value, literal)
            return result == .orderedAscending || result == .orderedSame
        case .present:
            return isPresent(value)
        }
    }

    // MARK: Equality

    private static func isEqual(_ value: SCIMValue, _ literal: SCIMComparisonValue) -> Bool {
        switch (value, literal) {
        case (.null, .null):
            return true
        case (.null, _), (_, .null):
            return false

        case (.bool(let lhs), .bool(let rhs)):
            return lhs == rhs
        // Tolerate clients that quote booleans (`active eq "true"`). This is
        // not conforming SCIM, but it is common enough — and was previously
        // broken in both spellings — that rejecting it helps nobody.
        case (.bool(let lhs), .string(let rhs)):
            return Bool(rhs.lowercased()).map { $0 == lhs } ?? false
        case (.string(let lhs), .bool(let rhs)):
            return Bool(lhs.lowercased()).map { $0 == rhs } ?? false

        case (.string(let lhs), .string(let rhs)):
            // SCIM string attributes default to caseExact = false.
            return lhs.caseInsensitiveCompare(rhs) == .orderedSame

        default:
            if let lhs = number(value), let rhs = number(literal) {
                return lhs == rhs
            }
            // A quoted numeric literal against a numeric attribute, or vice versa.
            if let lhs = text(value), let rhs = textLiteral(literal) {
                return lhs.caseInsensitiveCompare(rhs) == .orderedSame
            }
            return false
        }
    }

    // MARK: Ordering

    private static func order(_ value: SCIMValue, _ literal: SCIMComparisonValue) -> ComparisonResult {
        if let lhs = number(value), let rhs = number(literal) {
            if lhs < rhs { return .orderedAscending }
            if lhs > rhs { return .orderedDescending }
            return .orderedSame
        }
        guard let lhs = text(value), let rhs = textLiteral(literal) else {
            return .orderedSame
        }
        return lhs.compare(rhs, options: .caseInsensitive)
    }

    private static func compareText(
        _ value: SCIMValue,
        _ literal: SCIMComparisonValue,
        _ test: (String, String) -> Bool
    ) -> Bool {
        guard let haystack = text(value), let needle = textLiteral(literal) else { return false }
        return test(haystack.lowercased(), needle.lowercased())
    }

    // MARK: Coercion

    private static func number(_ value: SCIMValue) -> Double? {
        switch value {
        case .int(let int): return Double(int)
        case .double(let double): return double
        case .string(let string): return Double(string)
        default: return nil
        }
    }

    private static func number(_ literal: SCIMComparisonValue) -> Double? {
        switch literal {
        case .int(let int): return Double(int)
        case .double(let double): return double
        case .string(let string): return Double(string)
        default: return nil
        }
    }

    private static func text(_ value: SCIMValue) -> String? {
        switch value {
        case .string(let string): return string
        case .int(let int): return String(int)
        case .double(let double): return String(double)
        case .bool(let bool): return bool ? "true" : "false"
        default: return nil
        }
    }

    private static func textLiteral(_ literal: SCIMComparisonValue) -> String? {
        switch literal {
        case .string(let string): return string
        case .int(let int): return String(int)
        case .double(let double): return String(double)
        case .bool(let bool): return bool ? "true" : "false"
        case .null: return nil
        }
    }
}
