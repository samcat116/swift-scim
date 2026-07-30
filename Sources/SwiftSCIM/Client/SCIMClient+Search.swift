import Foundation

// MARK: - Search Operations
extension SCIMClient {

    /// Perform a cross-resource search using the /.search endpoint
    /// - Parameter searchRequest: The search request parameters
    /// - Returns: Search response containing mixed resource types
    public func search(_ searchRequest: SCIMSearchRequest) async throws -> SCIMSearchResponse {
        return try await post(
            path: [".search"],
            body: searchRequest,
            responseType: SCIMSearchResponse.self
        )
    }

    /// Search for users using the /.search endpoint
    /// - Parameter searchRequest: The search request parameters
    /// - Returns: List response containing users
    public func searchUsersViaSearchEndpoint(_ searchRequest: SCIMSearchRequest) async throws -> SCIMListResponse<SCIMUser> {
        try await search(searchRequest, as: SCIMUser.self)
    }

    /// Search for groups using the /.search endpoint
    /// - Parameter searchRequest: The search request parameters
    /// - Returns: List response containing groups
    public func searchGroupsViaSearchEndpoint(_ searchRequest: SCIMSearchRequest) async throws -> SCIMListResponse<SCIMGroup> {
        try await search(searchRequest, as: SCIMGroup.self)
    }

    /// Search the `/.search` endpoint for a single known resource type.
    ///
    /// The response body is decoded straight into the target type. The previous
    /// implementation decoded into a generic representation and then re-encoded
    /// and re-decoded every element individually — three passes over the data
    /// where one suffices.
    public func search<R: SCIMResource>(
        _ searchRequest: SCIMSearchRequest,
        as type: R.Type
    ) async throws -> SCIMListResponse<R> {
        try await post(
            path: [".search"],
            body: searchRequest,
            responseType: SCIMListResponse<R>.self
        )
    }

    /// Perform a bulk operation
    /// - Parameter bulkRequest: The bulk request containing multiple operations
    /// - Returns: Bulk response with operation results
    public func bulk(_ bulkRequest: SCIMBulkRequest) async throws -> SCIMBulkResponse {
        return try await post(
            path: ["Bulk"],
            body: bulkRequest,
            responseType: SCIMBulkResponse.self
        )
    }

    /// Get service provider configuration
    /// - Returns: Service provider configuration
    public func getServiceProviderConfig() async throws -> SCIMServiceProviderConfig {
        return try await get(
            path: ["ServiceProviderConfig"],
            responseType: SCIMServiceProviderConfig.self
        )
    }

    /// Get resource types
    /// - Returns: List of supported resource types
    public func getResourceTypes() async throws -> SCIMListResponse<SCIMResourceType> {
        return try await get(
            path: ["ResourceTypes"],
            responseType: SCIMListResponse<SCIMResourceType>.self
        )
    }

    /// Get schemas
    /// - Returns: List of supported schemas
    public func getSchemas() async throws -> SCIMListResponse<SCIMSchema> {
        return try await get(
            path: ["Schemas"],
            responseType: SCIMListResponse<SCIMSchema>.self
        )
    }

    /// Get a specific schema by ID
    /// - Parameter schemaId: The schema ID (URI)
    /// - Returns: The schema definition
    public func getSchema(id schemaId: String) async throws -> SCIMSchema {
        // The id is a URI; percent-encoding is handled when the path is built,
        // so passing it through pre-encoded would double-escape it.
        return try await get(
            path: ["Schemas", schemaId],
            responseType: SCIMSchema.self
        )
    }
}

/// SCIM search request for the /.search endpoint
public struct SCIMSearchRequest: Codable, Sendable, Hashable {
    public let schemas: [String]
    public let attributes: [String]?
    public let excludedAttributes: [String]?
    public let filter: String?
    public let sortBy: String?
    public let sortOrder: String?
    public let startIndex: Int?
    public let count: Int?

    public init(
        attributes: [String]? = nil,
        excludedAttributes: [String]? = nil,
        filter: String? = nil,
        sortBy: String? = nil,
        sortOrder: String? = nil,
        startIndex: Int? = nil,
        count: Int? = nil
    ) {
        self.schemas = ["urn:ietf:params:scim:api:messages:2.0:SearchRequest"]
        self.attributes = attributes
        self.excludedAttributes = excludedAttributes
        self.filter = filter
        self.sortBy = sortBy
        self.sortOrder = sortOrder
        self.startIndex = startIndex
        self.count = count
    }

    public init(queryParameters: SCIMQueryParameters) {
        self.init(
            attributes: queryParameters.attributes,
            excludedAttributes: queryParameters.excludedAttributes,
            filter: queryParameters.filter?.expression,
            sortBy: queryParameters.sortBy,
            sortOrder: queryParameters.sortOrder?.rawValue,
            startIndex: queryParameters.startIndex,
            count: queryParameters.count
        )
    }
}

/// SCIM search response from the /.search endpoint
public struct SCIMSearchResponse: Codable, Sendable, Hashable {
    public let schemas: [String]
    public let totalResults: Int
    public let startIndex: Int?
    public let itemsPerPage: Int?
    public let Resources: [SCIMGenericResource]
}

/// Generic SCIM resource for mixed search results
///
/// Unknown attributes are retained as `SCIMValue`, which is `Sendable`. The
/// previous `AnyCodable` box wrapped `Any`, which made this type — and every
/// type containing it, including `SCIMSearchResponse` — non-`Sendable`. Under
/// Swift 6 that meant `search(_:)` could not be called at all: returning its
/// result from the client to a caller was a compile error.
public struct SCIMGenericResource: Codable, Sendable, Hashable {
    public let id: String?
    public let externalId: String?
    public let meta: SCIMResourceMeta?
    public let schemas: [String]

    /// Attributes beyond the common ones, keyed by attribute name.
    public let additionalProperties: [String: SCIMValue]

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: DynamicCodingKey.self)

        id = try container.decodeIfPresent(String.self, forKey: DynamicCodingKey("id"))
        externalId = try container.decodeIfPresent(String.self, forKey: DynamicCodingKey("externalId"))
        meta = try container.decodeIfPresent(SCIMResourceMeta.self, forKey: DynamicCodingKey("meta"))
        schemas = try container.decode([String].self, forKey: DynamicCodingKey("schemas"))

        var additional: [String: SCIMValue] = [:]
        for key in container.allKeys where !Self.commonKeys.contains(key.stringValue) {
            additional[key.stringValue] = try container.decode(SCIMValue.self, forKey: key)
        }
        additionalProperties = additional
    }

    public func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: DynamicCodingKey.self)

        try container.encodeIfPresent(id, forKey: DynamicCodingKey("id"))
        try container.encodeIfPresent(externalId, forKey: DynamicCodingKey("externalId"))
        try container.encodeIfPresent(meta, forKey: DynamicCodingKey("meta"))
        try container.encode(schemas, forKey: DynamicCodingKey("schemas"))

        for (key, value) in additionalProperties {
            try container.encode(value, forKey: DynamicCodingKey(key))
        }
    }

    /// Decode this generic resource into a concrete type.
    public func decode<R: Decodable>(as type: R.Type) throws -> R {
        try SCIMValue(self).decode(as: type)
    }

    private static let commonKeys: Set<String> = ["id", "externalId", "meta", "schemas"]
}

/// Helper for dynamic coding keys
struct DynamicCodingKey: CodingKey {
    let stringValue: String
    let intValue: Int? = nil

    init(_ stringValue: String) {
        self.stringValue = stringValue
    }

    init?(stringValue: String) {
        self.stringValue = stringValue
    }

    init?(intValue: Int) {
        return nil
    }
}

extension SCIMValue {
    /// Build a `SCIMValue` from a generic resource.
    init(_ resource: SCIMGenericResource) throws(SCIMServerError) {
        try self.init(encoding: resource)
    }
}
