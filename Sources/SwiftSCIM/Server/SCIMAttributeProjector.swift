import Foundation

/// Projects (includes/excludes) attributes from SCIM resources (RFC 7644 Section 3.4.2.5)
///
/// SCIM supports two attribute filtering mechanisms:
/// - `attributes`: Only include specified attributes
/// - `excludedAttributes`: Include all attributes except those specified
///
/// These are mutually exclusive; if both are specified, `attributes` takes precedence.
///
/// Example:
/// ```swift
/// // Include only specific attributes
/// let projected = try SCIMAttributeProjector.include(
///     attributes: ["userName", "name.familyName", "emails"],
///     in: user
/// )
///
/// // Exclude specific attributes
/// let projected = try SCIMAttributeProjector.exclude(
///     attributes: ["password", "phoneNumbers"],
///     from: user
/// )
/// ```
///
/// Projection produces a `SCIMValue` rather than a concrete resource type. A
/// projected resource is a *partial* representation and generally will not
/// satisfy its own Swift type — `SCIMUser.userName` is non-optional, so
/// `attributes=displayName` cannot round-trip through `SCIMUser`. Returning the
/// JSON representation is what makes the feature usable; encode it directly
/// into the response body.
public struct SCIMAttributeProjector {
    /// Project a resource down to the requested attributes.
    public static func include<R: SCIMResource>(
        attributes: [String],
        in resource: R
    ) throws(SCIMServerError) -> SCIMValue {
        include(attributes: attributes, in: try SCIMValue(encoding: resource))
    }

    /// Project a resource representation down to the requested attributes.
    public static func include(attributes: [String], in value: SCIMValue) -> SCIMValue {
        guard let object = value.objectValue else { return value }

        // `schemas`, `id`, and `meta` are always returned (RFC 7643 §7,
        // "returned: always").
        var result: [String: SCIMValue] = [:]
        for key in Self.alwaysReturned {
            if let existing = object[key] { result[key] = existing }
        }

        for (root, subPaths) in Self.group(attributes) {
            guard let existing = object[root] else { continue }
            result[root] = subPaths.isEmpty ? existing : project(existing, keeping: subPaths)
        }

        return .object(result)
    }

    /// Remove the given attributes from a resource.
    public static func exclude<R: SCIMResource>(
        attributes excludedAttributes: [String],
        from resource: R
    ) throws(SCIMServerError) -> SCIMValue {
        exclude(attributes: excludedAttributes, from: try SCIMValue(encoding: resource))
    }

    /// Remove the given attributes from a resource representation.
    public static func exclude(attributes excludedAttributes: [String], from value: SCIMValue) -> SCIMValue {
        guard var object = value.objectValue else { return value }

        for attribute in excludedAttributes {
            let components = attribute.split(separator: ".").map(String.init)
            guard let root = components.first, !Self.neverExcluded.contains(root) else { continue }

            if components.count == 1 {
                object.removeValue(forKey: root)
            } else if let child = object[root] {
                object[root] = remove(Array(components.dropFirst()), from: child)
            }
        }

        return .object(object)
    }

    /// Apply projection based on query parameters
    /// - Parameters:
    ///   - resource: The resource to project
    ///   - query: Server query with attributes/excludedAttributes
    /// - Returns: The projected representation
    public static func project<R: SCIMResource>(
        _ resource: R,
        using query: SCIMServerQuery
    ) throws(SCIMServerError) -> SCIMValue {
        try project(SCIMValue(encoding: resource), using: query)
    }

    /// Apply projection based on query parameters.
    public static func project(_ value: SCIMValue, using query: SCIMServerQuery) -> SCIMValue {
        if let attributes = query.attributes, !attributes.isEmpty {
            return include(attributes: attributes, in: value)
        }
        if let excluded = query.excludedAttributes, !excluded.isEmpty {
            return exclude(attributes: excluded, from: value)
        }
        return value
    }

    // MARK: - Private Helpers

    private static let alwaysReturned = ["schemas", "id", "meta"]
    private static let neverExcluded: Set<String> = ["schemas", "id"]

    /// Group `["name.familyName", "name.givenName", "emails"]` into
    /// `["name": [["familyName"], ["givenName"]], "emails": []]`.
    private static func group(_ attributes: [String]) -> [String: [[String]]] {
        var grouped: [String: [[String]]] = [:]
        for attribute in attributes {
            let components = attribute.split(separator: ".").map(String.init)
            guard let root = components.first else { continue }
            let tail = Array(components.dropFirst())
            if tail.isEmpty {
                // A bare root selects the whole attribute, overriding any
                // narrower sub-attribute selections for it.
                grouped[root] = []
            } else if grouped[root] == nil {
                grouped[root] = [tail]
            } else if grouped[root]?.isEmpty == false {
                grouped[root]?.append(tail)
            }
        }
        return grouped
    }

    /// Keep only the listed sub-paths within a value, descending into arrays.
    private static func project(_ value: SCIMValue, keeping paths: [[String]]) -> SCIMValue {
        if let elements = value.arrayValue {
            return .array(elements.map { project($0, keeping: paths) })
        }

        guard let object = value.objectValue else { return value }

        var result: [String: SCIMValue] = [:]
        for path in paths {
            guard let head = path.first, let child = object[head] else { continue }
            let tail = Array(path.dropFirst())

            if tail.isEmpty {
                result[head] = child
            } else {
                let projected = project(child, keeping: [tail])
                if let existing = result[head]?.objectValue, let addition = projected.objectValue {
                    result[head] = .object(existing.merging(addition) { _, new in new })
                } else {
                    result[head] = projected
                }
            }
        }
        return .object(result)
    }

    /// Remove a nested path from a value, descending into arrays.
    private static func remove(_ path: [String], from value: SCIMValue) -> SCIMValue {
        if let elements = value.arrayValue {
            return .array(elements.map { remove(path, from: $0) })
        }

        guard var object = value.objectValue, let head = path.first else { return value }

        if path.count == 1 {
            object.removeValue(forKey: head)
        } else if let child = object[head] {
            object[head] = remove(Array(path.dropFirst()), from: child)
        }
        return .object(object)
    }
}
