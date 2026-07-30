import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Main SCIM client for interacting with SCIM endpoints
///
/// The client is an immutable `Sendable` value. It was previously an `actor`,
/// but it holds no mutable state — `URLSession` is thread-safe and the coders
/// are configured once and never touched again — so the isolation bought no
/// safety while imposing an executor hop on every call and forcing callers to
/// `await` even to construct one. Any mutable state belongs to the
/// authentication provider, which is independently isolated.
public struct SCIMClient: Sendable {
    private let baseURL: URL
    private let httpClient: URLSession
    private let authenticationProvider: (any SCIMAuthenticationProvider)?

    /// JSON encoder configured for SCIM.
    ///
    /// Deliberately not `public`: `JSONEncoder` is a mutable class, so a public
    /// binding would let any caller reconfigure the client's encoding from any
    /// thread while requests are in flight.
    let encoder: JSONEncoder

    /// JSON decoder configured for SCIM.
    let decoder: JSONDecoder

    public init(
        baseURL: URL,
        authenticationProvider: (any SCIMAuthenticationProvider)? = nil,
        httpClient: URLSession = .shared
    ) {
        self.baseURL = baseURL
        self.authenticationProvider = authenticationProvider
        self.httpClient = httpClient

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .scimISO8601
        self.encoder = encoder

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .scimISO8601
        self.decoder = decoder
    }

    /// Parse an RFC 3339 timestamp, with or without fractional seconds.
    internal static func parseSCIMDate(_ string: String) -> Date? {
        SCIMDateFormat.date(from: string)
    }

    // MARK: - Request Construction

    /// Characters permitted unescaped in a single path component.
    private static let pathComponentAllowed: CharacterSet = {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove("/")
        return allowed
    }()

    /// Build the URL for a request from discrete path components.
    ///
    /// Taking components rather than a pre-joined string is what makes this
    /// safe: a resource id is exactly one component, so it cannot introduce
    /// path structure no matter what it contains. Each component is
    /// percent-encoded individually and relative segments are rejected.
    /// Interpolating a raw id into a path string previously let `../../admin`
    /// escape the SCIM base path once `URLSession` normalised the URL.
    private func url(for path: [String], queryParameters: SCIMQueryParameters?) throws -> URL {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: true) else {
            throw SCIMClientError.invalidURL(baseURL.absoluteString)
        }

        var encodedPath = components.percentEncodedPath
        while encodedPath.hasSuffix("/") { encodedPath.removeLast() }

        for component in path {
            guard !component.isEmpty, component != ".", component != ".." else {
                throw SCIMClientError.invalidURL("Path component '\(component)' is not allowed")
            }
            guard let escaped = component.addingPercentEncoding(
                withAllowedCharacters: Self.pathComponentAllowed
            ) else {
                throw SCIMClientError.invalidURL(component)
            }
            encodedPath += "/" + escaped
        }

        components.percentEncodedPath = encodedPath

        if let queryParameters, !queryParameters.queryItems.isEmpty {
            components.queryItems = queryParameters.queryItems
        }

        guard let final = components.url else {
            throw SCIMClientError.invalidURL(path.joined(separator: "/"))
        }
        return final
    }

    /// Perform a raw HTTP request
    private func performRequest(
        method: HTTPMethod,
        path: [String],
        queryParameters: SCIMQueryParameters? = nil,
        body: Data? = nil,
        headers: [String: String] = [:]
    ) async throws -> (Data, HTTPURLResponse) {

        var request = URLRequest(url: try url(for: path, queryParameters: queryParameters))
        request.httpMethod = method.rawValue
        request.httpBody = body

        request.setValue("application/scim+json", forHTTPHeaderField: "Accept")
        if body != nil {
            request.setValue("application/scim+json", forHTTPHeaderField: "Content-Type")
        }

        for (key, value) in headers {
            request.setValue(value, forHTTPHeaderField: key)
        }

        if let authenticationProvider {
            let authHeaders: [String: String]
            do {
                authHeaders = try await authenticationProvider.authenticationHeaders()
            } catch {
                throw SCIMClientError.authenticationFailed
            }
            for (key, value) in authHeaders {
                request.setValue(value, forHTTPHeaderField: key)
            }
        }

        do {
            let (data, response) = try await httpClient.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse else {
                throw SCIMClientError.networkError(URLError(.badServerResponse))
            }

            switch httpResponse.statusCode {
            case 200...299:
                return (data, httpResponse)
            case 401:
                throw SCIMClientError.authenticationFailed
            case 403:
                throw SCIMClientError.permissionDenied
            case 404:
                throw SCIMClientError.resourceNotFound
            case 409:
                throw SCIMClientError.resourceConflict
            case 429:
                throw SCIMClientError.rateLimitExceeded
            case 500...599:
                throw SCIMClientError.serverError
            default:
                if let errorResponse = try? decoder.decode(SCIMErrorResponse.self, from: data) {
                    throw SCIMClientError.scimError(errorResponse)
                }
                throw SCIMClientError.httpError(statusCode: httpResponse.statusCode, data: data)
            }

        } catch let error as SCIMClientError {
            throw error
        } catch {
            throw SCIMClientError.networkError(error)
        }
    }

    /// Perform a GET request and decode the response
    internal func get<T: Decodable & Sendable>(
        path: [String],
        queryParameters: SCIMQueryParameters? = nil,
        responseType: T.Type
    ) async throws -> T {
        let (data, _) = try await performRequest(
            method: .GET,
            path: path,
            queryParameters: queryParameters
        )
        return try decode(responseType, from: data)
    }

    /// Perform a POST request with a body and decode the response
    internal func post<T: Encodable & Sendable, R: Decodable & Sendable>(
        path: [String],
        body: T,
        responseType: R.Type
    ) async throws -> R {
        let (data, _) = try await performRequest(
            method: .POST,
            path: path,
            body: try encode(body)
        )
        return try decode(responseType, from: data)
    }

    /// Perform a PUT request with a body and decode the response
    internal func put<T: Encodable & Sendable, R: Decodable & Sendable>(
        path: [String],
        body: T,
        responseType: R.Type
    ) async throws -> R {
        let (data, _) = try await performRequest(
            method: .PUT,
            path: path,
            body: try encode(body)
        )
        return try decode(responseType, from: data)
    }

    /// Perform a PATCH request with a body and decode the response.
    /// Returns nil when the server replies 204 No Content (or an empty body),
    /// which SCIM providers may do for a successful PATCH (RFC 7644 §3.5.2).
    internal func patch<T: Encodable & Sendable, R: Decodable & Sendable>(
        path: [String],
        body: T,
        responseType: R.Type
    ) async throws -> R? {
        let (data, response) = try await performRequest(
            method: .PATCH,
            path: path,
            body: try encode(body)
        )

        if response.statusCode == 204 || data.isEmpty {
            return nil
        }
        return try decode(responseType, from: data)
    }

    /// Perform a DELETE request
    internal func delete(path: [String]) async throws {
        _ = try await performRequest(method: .DELETE, path: path)
    }

    // MARK: - Coding

    internal func encode<T: Encodable>(_ value: T) throws -> Data {
        do {
            return try encoder.encode(value)
        } catch {
            throw SCIMClientError.encodingError(error)
        }
    }

    internal func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw SCIMClientError.decodingError(error)
        }
    }
}

/// HTTP methods
private enum HTTPMethod: String {
    case GET
    case POST
    case PUT
    case PATCH
    case DELETE
}
