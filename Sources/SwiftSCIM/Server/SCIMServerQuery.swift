import Foundation

/// Query parameters for server-side SCIM operations
public struct SCIMServerQuery: Sendable, Hashable {
    /// Raw filter string (unparsed)
    public let filterString: String?

    /// Parsed filter expression (nil means no filter)
    public let filter: SCIMFilterExpression?

    /// Attributes to include in response
    public let attributes: [String]?

    /// Attributes to exclude from response
    public let excludedAttributes: [String]?

    /// Sort attribute
    public let sortBy: String?

    /// Sort direction
    public let sortOrder: SortOrder

    /// Starting index (1-based per SCIM spec)
    public let startIndex: Int

    /// Maximum results to return
    public let count: Int

    /// Sort order options
    public enum SortOrder: String, Sendable, Hashable {
        case ascending
        case descending
    }

    public init(
        filterString: String? = nil,
        filter: SCIMFilterExpression? = nil,
        attributes: [String]? = nil,
        excludedAttributes: [String]? = nil,
        sortBy: String? = nil,
        sortOrder: SortOrder = .ascending,
        startIndex: Int = 1,
        count: Int = 100
    ) {
        self.filterString = filterString
        self.filter = filter
        self.attributes = attributes
        self.excludedAttributes = excludedAttributes
        self.sortBy = sortBy
        self.sortOrder = sortOrder
        self.startIndex = startIndex
        self.count = count
    }

    /// Initialize from raw query parameters
    /// - Parameters:
    ///   - parameters: Dictionary of query parameter strings
    ///   - maxResults: Maximum allowed results (server configuration)
    ///   - defaultCount: Default page size if not specified
    public init(
        from parameters: [String: String],
        maxResults: Int = 1000,
        defaultCount: Int = 100
    ) throws(SCIMServerError) {
        self.filterString = parameters["filter"]

        // Parse filter if present
        if let filterString = parameters["filter"], !filterString.isEmpty {
            self.filter = try SCIMFilterParser.parse(filterString)
        } else {
            self.filter = nil
        }

        self.attributes = Self.attributeList(parameters["attributes"])
        self.excludedAttributes = Self.attributeList(parameters["excludedAttributes"])

        // Parse sorting
        self.sortBy = parameters["sortBy"]

        if let sortOrderStr = parameters["sortOrder"]?.lowercased() {
            self.sortOrder = sortOrderStr == "descending" ? .descending : .ascending
        } else {
            self.sortOrder = .ascending
        }

        // Parse pagination
        if let startIndexStr = parameters["startIndex"], let startIndex = Int(startIndexStr) {
            self.startIndex = max(1, startIndex)
        } else {
            self.startIndex = 1
        }

        if let countStr = parameters["count"], let count = Int(countStr) {
            self.count = min(max(1, count), maxResults)
        } else {
            self.count = min(defaultCount, maxResults)
        }
    }

    /// Splits the comma-separated value of `attributes` or `excludedAttributes`.
    static func attributeList(_ parameter: String?) -> [String]? {
        guard let parameter, !parameter.isEmpty else { return nil }
        return parameter.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }
    }

    /// Initialize from the body of a `POST /.search` request (RFC 7644 Section 3.4.3)
    /// - Parameters:
    ///   - request: The decoded request body
    ///   - maxResults: Maximum allowed results (server configuration)
    ///   - defaultCount: Default page size if not specified
    public init(
        from request: SCIMSearchRequest,
        maxResults: Int = 1000,
        defaultCount: Int = 100
    ) throws(SCIMServerError) {
        var parameters: [String: String] = [:]
        parameters["filter"] = request.filter
        parameters["attributes"] = request.attributes?.joined(separator: ",")
        parameters["excludedAttributes"] = request.excludedAttributes?.joined(separator: ",")
        parameters["sortBy"] = request.sortBy
        parameters["sortOrder"] = request.sortOrder
        parameters["startIndex"] = request.startIndex.map(String.init)
        parameters["count"] = request.count.map(String.init)
        try self.init(from: parameters, maxResults: maxResults, defaultCount: defaultCount)
    }

    /// The zero-based offset for array slicing
    public var offset: Int {
        max(0, startIndex - 1)
    }
}
