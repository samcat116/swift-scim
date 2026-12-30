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
        let paths = attributes.compactMap { path(of: $0, in: object) }
        guard var result = project(value, keeping: paths).objectValue else { return value }
        for key in Self.alwaysReturned {
            if let existing = object[key] { result[key] = existing }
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
            guard let path = path(of: attribute, in: object), let root = path.first,
                !Self.alwaysReturned.contains(where: { $0.caseInsensitiveCompare(root) == .orderedSame })
            else { continue }
            object = remove(path, from: .object(object)).objectValue ?? object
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
        project(value, attributes: query.attributes, excludedAttributes: query.excludedAttributes)
    }

    static func project(
        _ value: SCIMValue, attributes: [String]?, excludedAttributes: [String]?
    ) -> SCIMValue {
        if let attributes, !attributes.isEmpty {
            return include(attributes: attributes, in: value)
        }
        if let excludedAttributes, !excludedAttributes.isEmpty {
            return exclude(attributes: excludedAttributes, from: value)
        }
        return value
    }

    // MARK: - Private Helpers

    /// Returned whatever the client asks for (RFC 7643 Section 7, "returned: always").
    private static let alwaysReturned = ["schemas", "id"]

    /// Splits an attribute such as `name.familyName` or
    /// `urn:ietf:params:scim:schemas:core:2.0:User:name.familyName` into its names.
    ///
    /// A schema's URI has dots too, so it is taken off first. The attributes of an
    /// extension sit in an object under its URI, those of the core schema don't.
    /// - Returns: nil for the attribute of a schema that the resource doesn't have.
    private static func path(of attribute: String, in object: [String: SCIMValue]) -> [String]? {
        guard attribute.lowercased().hasPrefix("urn:") else {
            let names = names(in: attribute[...])
            return names.isEmpty ? nil : names
        }
        let schemas = (object["schemas"]?.arrayValue ?? []).compactMap(\.stringValue)
        // An extension without values has no object either. The core schema is the one
        // that says so, or else the one that comes first.
        let withoutObject = schemas.filter { key($0, in: object) == nil }
        let core = withoutObject.first { $0.lowercased().contains(":schemas:core:") } ?? withoutObject.first
        for schema in schemas {
            guard let range = attribute.range(of: schema, options: [.caseInsensitive, .anchored]) else { continue }
            let extensionKey = key(schema, in: object).map { [$0] } ?? []
            let rest = attribute[range.upperBound...]
            guard rest.isEmpty || rest.first == ":" else { continue }
            if extensionKey.isEmpty, schema != core { return nil }
            if rest.isEmpty { return extensionKey.isEmpty ? nil : extensionKey }
            return extensionKey + names(in: rest.dropFirst())
        }
        return nil
    }

    private static func names(in path: Substring) -> [String] {
        path.split(separator: "." as Character).map(String.init)
    }

    /// The object's own spelling of a name. Attribute names ignore case (RFC 7643 Section 2.1).
    private static func key(_ name: String, in object: [String: SCIMValue]) -> String? {
        object[name] != nil ? name : object.keys.first { $0.caseInsensitiveCompare(name) == .orderedSame }
    }

    /// Keep only the listed sub-paths within a value, descending into arrays.
    /// An empty path keeps the whole value.
    private static func project(_ value: SCIMValue, keeping paths: [[String]]) -> SCIMValue {
        guard !paths.contains([]) else { return value }
        if let elements = value.arrayValue {
            return .array(elements.map { project($0, keeping: paths) })
        }
        guard let object = value.objectValue else { return value }

        var selected: [String: [[String]]] = [:]
        for path in paths {
            guard let head = path.first, let key = key(head, in: object) else { continue }
            selected[key, default: []].append(Array(path.dropFirst()))
        }
        return .object(
            selected.reduce(into: [:]) { result, selection in
                result[selection.key] = object[selection.key].map { project($0, keeping: selection.value) }
            })
    }

    /// Remove a nested path from a value, descending into arrays.
    private static func remove(_ path: [String], from value: SCIMValue) -> SCIMValue {
        if let elements = value.arrayValue {
            return .array(elements.map { remove(path, from: $0) })
        }

        guard var object = value.objectValue, let head = path.first, let key = key(head, in: object) else {
            return value
        }

        if path.count == 1 {
            object.removeValue(forKey: key)
        } else if let child = object[key] {
            object[key] = remove(Array(path.dropFirst()), from: child)
        }
        return .object(object)
    }
}
