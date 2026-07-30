import Foundation

/// Parses SCIM attribute path expressions (RFC 7644 Section 3.5.2)
///
/// SCIM paths support:
/// - Simple attributes: `userName`, `displayName`
/// - Nested attributes: `name.familyName`, `name.givenName`
/// - Indexed attributes with filter: `emails[type eq "work"]`
/// - Nested within indexed: `emails[type eq "work"].value`
///
/// Example paths:
/// - `userName`
/// - `name.familyName`
/// - `emails[type eq "work"].value`
/// - `addresses[type eq "home"]`
public struct SCIMPathParser {
    /// A parsed SCIM path
    public struct ParsedPath: Sendable, Hashable {
        /// The path segments
        public let segments: [PathSegment]

        /// Whether this path is empty
        public var isEmpty: Bool { segments.isEmpty }

        /// The root attribute name
        public var rootAttribute: String? {
            guard let first = segments.first else { return nil }
            switch first {
            case .attribute(let name), .indexedAttribute(let name, _):
                return name
            case .subAttribute:
                return nil
            }
        }

        public init(segments: [PathSegment]) {
            self.segments = segments
        }
    }

    /// A segment of a SCIM path
    public enum PathSegment: Sendable, Hashable {
        /// A simple attribute: `userName`
        case attribute(String)

        /// An indexed attribute with a value-selection filter: `emails[type eq "work"]`
        case indexedAttribute(String, filter: String)

        /// A sub-attribute: `.value` (the part after a dot)
        case subAttribute(String)

        /// The attribute name, regardless of segment kind.
        var name: String {
            switch self {
            case .attribute(let name), .indexedAttribute(let name, _), .subAttribute(let name):
                return name
            }
        }

        /// The value-selection filter, if this segment carries one.
        var filter: String? {
            guard case .indexedAttribute(_, let filter) = self else { return nil }
            return filter
        }
    }

    /// Parse a SCIM path string
    /// - Parameter path: The path string to parse
    /// - Returns: The parsed path
    /// - Throws: `SCIMServerError.invalidPath` if the path is malformed
    public static func parse(_ path: String) throws(SCIMServerError) -> ParsedPath {
        let trimmed = path.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else {
            return ParsedPath(segments: [])
        }

        var segments: [PathSegment] = []
        var remaining = trimmed[...]
        var isFirst = true

        while !remaining.isEmpty {
            if !isFirst {
                guard remaining.first == "." else {
                    throw .invalidPath(detail: "Expected '.' in path: \(path)")
                }
                remaining = remaining.dropFirst()
            }
            isFirst = false

            var attributeName = ""
            while let char = remaining.first, char != "[", char != "." {
                attributeName.append(char)
                remaining = remaining.dropFirst()
            }

            guard !attributeName.isEmpty else {
                throw .invalidPath(detail: "Empty attribute name in path: \(path)")
            }

            guard remaining.first == "[" else {
                segments.append(segments.isEmpty ? .attribute(attributeName) : .subAttribute(attributeName))
                continue
            }

            // A value-selection filter applies wherever it appears. The previous
            // implementation only honoured one on the first segment and silently
            // discarded it everywhere else.
            remaining = remaining.dropFirst()
            var filterContent = ""
            var depth = 1
            var inString = false

            while let char = remaining.popFirst() {
                if inString {
                    filterContent.append(char)
                    if char == "\\", let escaped = remaining.popFirst() {
                        filterContent.append(escaped)
                    } else if char == "\"" {
                        inString = false
                    }
                    continue
                }
                switch char {
                case "\"":
                    inString = true
                    filterContent.append(char)
                case "[":
                    depth += 1
                    filterContent.append(char)
                case "]":
                    depth -= 1
                    if depth > 0 {
                        filterContent.append(char)
                    }
                default:
                    filterContent.append(char)
                }
                if depth == 0 { break }
            }

            guard depth == 0 else {
                throw .invalidPath(detail: "Unmatched bracket in path: \(path)")
            }

            segments.append(.indexedAttribute(attributeName, filter: filterContent))
        }

        return ParsedPath(segments: segments)
    }
}

// MARK: - Path Navigation

extension SCIMPathParser.ParsedPath {
    /// Navigate to the value at this path.
    /// - Returns: The value at the path, or nil if not found.
    public func navigate(in value: SCIMValue) -> SCIMValue? {
        var current = value

        for segment in segments {
            guard let child = current[segment.name] else { return nil }

            guard let filter = segment.filter else {
                current = child
                continue
            }

            guard let elements = child.arrayValue,
                  let matches = try? Self.matching(elements, filter: filter),
                  let first = matches.first else {
                return nil
            }
            current = elements[first]
        }

        return current
    }

    /// Set the value at this path, creating intermediate objects as needed.
    /// - Throws: `SCIMServerError.noTarget` if a value-selection filter matches nothing.
    public func setValue(_ newValue: SCIMValue, in target: inout SCIMValue) throws(SCIMServerError) {
        guard !segments.isEmpty else {
            throw .invalidPath(detail: "Cannot set a value at an empty path")
        }
        target = try Self.set(newValue, in: target, segments: segments[...])
    }

    private static func set(
        _ newValue: SCIMValue,
        in target: SCIMValue,
        segments: ArraySlice<SCIMPathParser.PathSegment>
    ) throws(SCIMServerError) -> SCIMValue {
        guard let segment = segments.first else { return newValue }
        let remaining = segments.dropFirst()

        var object = target.objectValue ?? [:]

        guard let filter = segment.filter else {
            let child = object[segment.name] ?? .object([:])
            object[segment.name] = remaining.isEmpty
                ? newValue
                : try set(newValue, in: child, segments: remaining)
            return .object(object)
        }

        guard let elements = object[segment.name]?.arrayValue else {
            throw .noTarget(detail: "No multi-valued attribute at path: \(segment.name)")
        }

        let matches = try matching(elements, filter: filter)
        guard !matches.isEmpty else {
            throw .noTarget(detail: "No value matches the filter: \(filter)")
        }

        var updated = elements
        for index in matches {
            if remaining.isEmpty {
                // RFC 7644 §3.5.2.3: replacing a matched element merges the
                // supplied sub-attributes into it.
                if let patch = newValue.objectValue, var existing = updated[index].objectValue {
                    existing.merge(patch) { _, new in new }
                    updated[index] = .object(existing)
                } else {
                    updated[index] = newValue
                }
            } else {
                updated[index] = try set(newValue, in: updated[index], segments: remaining)
            }
        }

        object[segment.name] = .array(updated)
        return .object(object)
    }

    /// Remove the value at this path.
    public func removeValue(from target: inout SCIMValue) throws(SCIMServerError) {
        guard !segments.isEmpty else {
            throw .invalidPath(detail: "Cannot remove a value at an empty path")
        }
        target = try Self.remove(from: target, segments: segments[...])
    }

    private static func remove(
        from target: SCIMValue,
        segments: ArraySlice<SCIMPathParser.PathSegment>
    ) throws(SCIMServerError) -> SCIMValue {
        guard let segment = segments.first, var object = target.objectValue else { return target }
        let remaining = segments.dropFirst()

        guard let filter = segment.filter else {
            if remaining.isEmpty {
                object.removeValue(forKey: segment.name)
            } else if let child = object[segment.name] {
                object[segment.name] = try remove(from: child, segments: remaining)
            }
            return .object(object)
        }

        guard let elements = object[segment.name]?.arrayValue else {
            return .object(object)
        }

        let matches = Set(try matching(elements, filter: filter))
        guard !matches.isEmpty else {
            throw .noTarget(detail: "No value matches the filter: \(filter)")
        }

        if remaining.isEmpty {
            // Every matching element is removed, not just the first.
            let kept = elements.enumerated()
                .filter { !matches.contains($0.offset) }
                .map(\.element)
            object[segment.name] = .array(kept)
        } else {
            var updated = elements
            for index in matches.sorted() {
                updated[index] = try remove(from: updated[index], segments: remaining)
            }
            object[segment.name] = .array(updated)
        }

        return .object(object)
    }

    /// Indices of the elements satisfying a value-selection filter.
    ///
    /// This runs the real filter engine rather than the previous hand-rolled
    /// `split(separator: " ")` matcher, which understood only `eq` and broke on
    /// any quoted value containing a space.
    private static func matching(
        _ elements: [SCIMValue],
        filter: String
    ) throws(SCIMServerError) -> [Int] {
        let expression = try SCIMFilterParser.parse(filter)
        var indices: [Int] = []
        for (index, element) in elements.enumerated() {
            if try SCIMFilterEvaluator.evaluate(expression, against: element) {
                indices.append(index)
            }
        }
        return indices
    }
}
