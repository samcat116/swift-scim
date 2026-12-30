import Foundation

/// Authentication context containing identity information
public struct SCIMAuthContext: Sendable, Hashable {
    /// The authenticated principal (user/service identity)
    public let principal: String

    /// Optional tenant identifier for multi-tenant servers
    public let tenantId: String?

    /// Custom attributes from authentication
    public let attributes: [String: String]

    public init(
        principal: String,
        tenantId: String? = nil,
        attributes: [String: String] = [:]
    ) {
        self.principal = principal
        self.tenantId = tenantId
        self.attributes = attributes
    }

    /// Anonymous auth context for unauthenticated requests
    public static let anonymous = SCIMAuthContext(principal: "anonymous")
}

/// Context passed to handlers for each request
public struct SCIMRequestContext: Sendable, Hashable {
    /// Authentication context
    public let auth: SCIMAuthContext

    /// Base URL of the SCIM server (for generating resource locations)
    public let baseURL: URL

    /// The original request
    public let request: SCIMRequest

    /// Request-scoped metadata
    public let metadata: [String: String]

    public init(
        auth: SCIMAuthContext,
        baseURL: URL,
        request: SCIMRequest,
        metadata: [String: String] = [:]
    ) {
        self.auth = auth
        self.baseURL = baseURL
        self.request = request
        self.metadata = metadata
    }

    /// Refuses the request if it has an `If-Match` header that doesn't name this version.
    ///
    /// The processor does this before every change. Call it again where you hold a lock
    /// on the resource, so that nobody can change it in between.
    /// - Throws: `SCIMServerError.preconditionFailed`
    public func requireMatch(version: String?) throws(SCIMServerError) {
        guard let ifMatch = request.ifMatch, !SCIMETag.matches(ifMatch, version: version) else { return }
        throw .preconditionFailed(detail: "The resource has changed since the version in If-Match")
    }

    /// The resource with only the attributes that the request asks for.
    func project<R: SCIMResource>(_ resource: R) throws(SCIMServerError) -> SCIMValue {
        try SCIMAttributeProjector.project(
            SCIMValue(encoding: resource),
            attributes: SCIMServerQuery.attributeList(request.queryParameters["attributes"]),
            excludedAttributes: SCIMServerQuery.attributeList(request.queryParameters["excludedAttributes"]))
    }

    /// Generate a resource location URL
    /// - Parameters:
    ///   - endpoint: The resource endpoint (e.g., "Users")
    ///   - id: The resource ID
    /// - Returns: The full location URL string
    public func resourceLocation(endpoint: String, id: String) -> String {
        baseURL.appendingPathComponent(endpoint).appendingPathComponent(id).absoluteString
    }
}
