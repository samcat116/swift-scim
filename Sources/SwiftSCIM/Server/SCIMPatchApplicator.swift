import Foundation

/// Applies SCIM PATCH operations to resources (RFC 7644 Section 3.5.2)
///
/// SCIM PATCH supports three operations:
/// - `add`: Add a new value or values to an attribute
/// - `remove`: Remove a value or attribute
/// - `replace`: Replace the value of an attribute
///
/// Example:
/// ```swift
/// let operations = [
///     SCIMPatchOperation.replace(path: "displayName", stringValue: "New Name"),
///     SCIMPatchOperation.add(path: "emails", value: .array([
///         .object(["value": .string("new@example.com"), "type": .string("work")])
///     ])),
///     SCIMPatchOperation.remove(path: "phoneNumbers")
/// ]
/// let patched = try SCIMPatchApplicator.apply(operations, to: user)
/// ```
public struct SCIMPatchApplicator {
    /// Apply PATCH operations to a resource
    /// - Parameters:
    ///   - operations: The operations to apply
    ///   - resource: The resource to modify
    /// - Returns: The modified resource
    /// - Throws: `SCIMServerError` if any operation fails. An operation that
    ///   leaves the resource unrepresentable — removing a required attribute,
    ///   say — surfaces as `badRequest`, not as an internal error.
    public static func apply<R: SCIMResource>(
        _ operations: [SCIMPatchOperation],
        to resource: R
    ) throws(SCIMServerError) -> R {
        var value = try SCIMValue(encoding: resource)
        for operation in operations {
            try applyOperation(operation, to: &value)
        }
        return try value.decode(as: R.self)
    }

    /// Apply PATCH operations to an already-converted resource representation.
    public static func apply(
        _ operations: [SCIMPatchOperation],
        to value: SCIMValue
    ) throws(SCIMServerError) -> SCIMValue {
        var result = value
        for operation in operations {
            try applyOperation(operation, to: &result)
        }
        return result
    }

    private static func applyOperation(
        _ operation: SCIMPatchOperation,
        to value: inout SCIMValue
    ) throws(SCIMServerError) {
        let previous = value
        switch operation.op {
        case .add:
            try applyAdd(path: operation.path, value: operation.value, to: &value)
        case .remove:
            try applyRemove(path: operation.path, from: &value)
            return
        case .replace:
            try applyReplace(path: operation.path, value: operation.value, to: &value)
        }
        demoteFormerPrimaries(in: &value, comparedTo: previous)
    }

    /// A value that becomes the primary one takes over from the one that was
    /// (RFC 7644 Section 3.5.2).
    private static func demoteFormerPrimaries(in value: inout SCIMValue, comparedTo previous: SCIMValue) {
        guard var attributes = value.objectValue else { return }
        for (name, attribute) in attributes {
            guard let elements = attribute.arrayValue,
                let before = previous[name]?.arrayValue
            else { continue }
            let primaries = elements.indices.filter { elements[$0]["primary"] == .bool(true) }
            let former = primaries.filter { before.indices.contains($0) && before[$0]["primary"] == .bool(true) }
            guard !former.isEmpty, former.count < primaries.count else { continue }
            var changed = elements
            for index in former {
                guard var element = changed[index].objectValue else { continue }
                element["primary"] = .bool(false)
                changed[index] = .object(element)
            }
            attributes[name] = .array(changed)
        }
        value = .object(attributes)
    }

    // MARK: - Add Operation

    private static func applyAdd(
        path: String?,
        value: SCIMPatchValue?,
        to target: inout SCIMValue
    ) throws(SCIMServerError) {
        guard let value else {
            throw .badRequest(detail: "Add operation requires a value", scimType: .invalidValue)
        }
        let newValue = value.scimValue

        guard let path, !path.isEmpty else {
            // No path: merge the supplied object into the resource.
            guard let object = newValue.objectValue else {
                throw .badRequest(
                    detail: "Add operation without a path requires an object value",
                    scimType: .invalidValue
                )
            }
            var merged = target.objectValue ?? [:]
            for (key, element) in object {
                if let existing = merged[key]?.arrayValue, let addition = element.arrayValue {
                    merged[key] = .array(existing + addition)
                } else {
                    merged[key] = element
                }
            }
            target = .object(merged)
            return
        }

        let parsed = try SCIMPathParser.parse(path)

        // Appending to a multi-valued attribute is the common case; anything
        // else replaces.
        if let existing = parsed.navigate(in: target)?.arrayValue {
            let appended = existing + (newValue.arrayValue ?? [newValue])
            try parsed.setValue(.array(appended), in: &target)
        } else {
            try parsed.setValue(newValue, in: &target)
        }
    }

    // MARK: - Remove Operation

    private static func applyRemove(path: String?, from target: inout SCIMValue) throws(SCIMServerError) {
        guard let path, !path.isEmpty else {
            throw .noTarget(detail: "Remove operation requires a path")
        }
        let parsed = try SCIMPathParser.parse(path)
        try parsed.removeValue(from: &target)
    }

    // MARK: - Replace Operation

    private static func applyReplace(
        path: String?,
        value: SCIMPatchValue?,
        to target: inout SCIMValue
    ) throws(SCIMServerError) {
        guard let value else {
            throw .badRequest(detail: "Replace operation requires a value", scimType: .invalidValue)
        }
        let newValue = value.scimValue

        guard let path, !path.isEmpty else {
            guard let object = newValue.objectValue else {
                throw .badRequest(
                    detail: "Replace operation without a path requires an object value",
                    scimType: .invalidValue
                )
            }
            var merged = target.objectValue ?? [:]
            merged.merge(object) { _, new in new }
            target = .object(merged)
            return
        }

        let parsed = try SCIMPathParser.parse(path)
        try parsed.setValue(newValue, in: &target)
    }
}

// MARK: - SCIMPatchValue Bridging

extension SCIMPatchValue {
    /// The equivalent `SCIMValue`.
    public var scimValue: SCIMValue {
        switch self {
        case .string(let value): return .string(value)
        case .number(let value):
            // Preserve integrality: SCIM integer attributes must not be
            // written back out as `3.0`.
            if let int = Int(exactly: value.rounded()), Double(int) == value {
                return .int(int)
            }
            return .double(value)
        case .boolean(let value): return .bool(value)
        case .null: return .null
        case .array(let values): return .array(values.map(\.scimValue))
        case .object(let values): return .object(values.mapValues(\.scimValue))
        }
    }

    /// Create from a `SCIMValue`.
    public init(_ value: SCIMValue) {
        switch value {
        case .null: self = .null
        case .bool(let bool): self = .boolean(bool)
        case .int(let int): self = .number(Double(int))
        case .double(let double): self = .number(double)
        case .string(let string): self = .string(string)
        case .array(let values): self = .array(values.map(SCIMPatchValue.init))
        case .object(let values): self = .object(values.mapValues(SCIMPatchValue.init))
        }
    }
}
