import Foundation

/// A fully typed, `Sendable` representation of a JSON value.
///
/// This is the currency type for every server-side operation that needs to
/// inspect or rewrite a resource generically — filter evaluation, PATCH
/// application, and attribute projection.
///
/// It replaces the `[String: Any]` dictionaries these paths used to build via
/// `JSONSerialization`. That mattered for two reasons:
///
/// - **Correctness.** `JSONSerialization` produces `NSNumber` for both booleans
///   and numbers, and `NSNumber` bridges to *every* numeric Swift type. A JSON
///   `true` would satisfy `as? Double` and compare as `1.0`, so `active eq true`
///   never matched. Decoding through `Codable` preserves the distinction.
/// - **Concurrency.** `[String: Any]` is not `Sendable`, so nothing built on it
///   could cross an isolation boundary.
public enum SCIMValue: Sendable, Hashable {
    case null
    case bool(Bool)
    case int(Int)
    case double(Double)
    case string(String)
    case array([SCIMValue])
    case object([String: SCIMValue])
}

// MARK: - Codable

extension SCIMValue: Codable {
    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()

        if container.decodeNil() {
            self = .null
        } else if let bool = try? container.decode(Bool.self) {
            // Must precede the numeric cases: a JSON `true` would otherwise be
            // captured as a number by lenient decoders.
            self = .bool(bool)
        } else if let int = try? container.decode(Int.self) {
            self = .int(int)
        } else if let double = try? container.decode(Double.self) {
            self = .double(double)
        } else if let string = try? container.decode(String.self) {
            self = .string(string)
        } else if let array = try? container.decode([SCIMValue].self) {
            self = .array(array)
        } else if let object = try? container.decode([String: SCIMValue].self) {
            self = .object(object)
        } else {
            throw DecodingError.dataCorruptedError(
                in: container,
                debugDescription: "Value is not valid JSON"
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .null: try container.encodeNil()
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        case .array(let value): try container.encode(value)
        case .object(let value): try container.encode(value)
        }
    }
}

// MARK: - Accessors

extension SCIMValue {
    /// The wrapped object, if this value is one.
    public var objectValue: [String: SCIMValue]? {
        guard case .object(let object) = self else { return nil }
        return object
    }

    /// The wrapped array, if this value is one.
    public var arrayValue: [SCIMValue]? {
        guard case .array(let array) = self else { return nil }
        return array
    }

    /// The wrapped string, if this value is one.
    public var stringValue: String? {
        guard case .string(let string) = self else { return nil }
        return string
    }

    /// The wrapped boolean, if this value is one.
    public var boolValue: Bool? {
        guard case .bool(let bool) = self else { return nil }
        return bool
    }

    /// Whether this value is JSON `null`.
    public var isNull: Bool {
        if case .null = self { return true }
        return false
    }

    /// Subscript into an object value.
    public subscript(key: String) -> SCIMValue? {
        objectValue?[key]
    }
}

// MARK: - Resource Conversion

extension SCIMValue {
    /// Coders used for resource ⇄ `SCIMValue` conversion.
    ///
    /// These are created once and never mutated, which is what makes sharing
    /// them safe. Previously each conversion allocated a fresh `JSONEncoder`
    /// *per resource*, which dominated the cost of filtering a collection.
    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .scimISO8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .scimISO8601
        return decoder
    }()

    /// Convert an encodable value into a `SCIMValue` tree.
    public init<T: Encodable>(encoding value: T) throws(SCIMServerError) {
        let data: Data
        do {
            data = try SCIMValue.encoder.encode(value)
        } catch {
            throw SCIMServerError.internalError(
                detail: "Failed to represent resource as JSON: \(error)"
            )
        }
        self = try SCIMValue.parse(data)
    }

    /// Decode this value back into a concrete type.
    ///
    /// - Throws: `SCIMServerError.badRequest` when the resulting JSON no longer
    ///   satisfies the target type — for example when a PATCH removed a
    ///   required attribute. Reporting that as a client error rather than
    ///   letting a raw `DecodingError` escape is what keeps these paths from
    ///   surfacing as HTTP 500.
    public func decode<T: Decodable>(as type: T.Type) throws(SCIMServerError) -> T {
        do {
            let data = try SCIMValue.encoder.encode(self)
            return try SCIMValue.decoder.decode(type, from: data)
        } catch let error as DecodingError {
            throw SCIMServerError.badRequest(
                detail: Self.describe(error),
                scimType: .invalidValue
            )
        } catch {
            throw SCIMServerError.internalError(detail: "\(error)")
        }
    }

    /// Render a `DecodingError` as an actionable SCIM `detail` string.
    ///
    /// Foundation's own message ("The data couldn't be read because it is
    /// missing.") names neither the attribute nor the problem.
    private static func describe(_ error: DecodingError) -> String {
        func path(_ context: DecodingError.Context) -> String {
            context.codingPath.map(\.stringValue).joined(separator: ".")
        }
        switch error {
        case .keyNotFound(let key, let context):
            let parent = path(context)
            let attribute = parent.isEmpty ? key.stringValue : "\(parent).\(key.stringValue)"
            return "Required attribute '\(attribute)' is missing"
        case .typeMismatch(let type, let context):
            return "Attribute '\(path(context))' has the wrong type; expected \(type)"
        case .valueNotFound(let type, let context):
            return "Attribute '\(path(context))' is null; expected \(type)"
        case .dataCorrupted(let context):
            let location = path(context)
            return location.isEmpty
                ? context.debugDescription
                : "Attribute '\(location)' is invalid: \(context.debugDescription)"
        @unknown default:
            return "Resource is not valid after applying the requested changes"
        }
    }
}
