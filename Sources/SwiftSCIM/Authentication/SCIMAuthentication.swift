import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Protocol for SCIM authentication providers
///
/// Providers return the headers to apply rather than mutating a `URLRequest`
/// in place. Passing `inout URLRequest` across an `async` boundary meant
/// copy-in/copy-out around every suspension point, tied the protocol to
/// `URLRequest`, and made composing two providers impossible.
public protocol SCIMAuthenticationProvider: Sendable {
    /// Headers to attach to an outgoing request.
    func authenticationHeaders() async throws -> [String: String]

    /// Check if authentication is valid
    var isValid: Bool { get async }

    /// Refresh authentication if possible
    func refresh() async throws
}

extension SCIMAuthenticationProvider {
    /// Apply this provider's headers to a request.
    public func authenticate(request: inout URLRequest) async throws {
        for (key, value) in try await authenticationHeaders() {
            request.setValue(value, forHTTPHeaderField: key)
        }
    }
}

/// Bearer token authentication provider
public actor BearerTokenAuthenticationProvider: SCIMAuthenticationProvider {
    private var token: String
    private let refreshToken: String?
    private let refreshHandler: (@Sendable (String?) async throws -> String)?

    public init(
        token: String,
        refreshToken: String? = nil,
        refreshHandler: (@Sendable (String?) async throws -> String)? = nil
    ) {
        self.token = token
        self.refreshToken = refreshToken
        self.refreshHandler = refreshHandler
    }

    public func authenticationHeaders() async throws -> [String: String] {
        ["Authorization": "Bearer \(token)"]
    }

    public var isValid: Bool {
        !token.isEmpty
    }

    public func refresh() async throws {
        guard let refreshHandler else {
            throw SCIMClientError.authenticationFailed
        }
        token = try await refreshHandler(refreshToken)
    }

    public func updateToken(_ newToken: String) {
        token = newToken
    }
}

/// OAuth 2.0 authentication provider
public actor OAuth2AuthenticationProvider: SCIMAuthenticationProvider {
    private var accessToken: String
    private let refreshToken: String?
    private let clientId: String
    private let clientSecret: String?
    private let tokenEndpoint: URL
    private let httpClient: URLSession

    public init(
        accessToken: String,
        refreshToken: String? = nil,
        clientId: String,
        clientSecret: String? = nil,
        tokenEndpoint: URL,
        httpClient: URLSession = .shared
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.clientId = clientId
        self.clientSecret = clientSecret
        self.tokenEndpoint = tokenEndpoint
        self.httpClient = httpClient
    }

    public func authenticationHeaders() async throws -> [String: String] {
        ["Authorization": "Bearer \(accessToken)"]
    }

    public var isValid: Bool {
        !accessToken.isEmpty
    }

    public func refresh() async throws {
        guard let refreshToken else {
            throw SCIMClientError.authenticationFailed
        }

        var request = URLRequest(url: tokenEndpoint)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        var bodyComponents = [
            "grant_type=refresh_token",
            "refresh_token=\(refreshToken.formURLEncoded)",
            "client_id=\(clientId.formURLEncoded)"
        ]

        if let clientSecret {
            bodyComponents.append("client_secret=\(clientSecret.formURLEncoded)")
        }

        request.httpBody = Data(bodyComponents.joined(separator: "&").utf8)

        do {
            let (data, response) = try await httpClient.data(for: request)

            guard let httpResponse = response as? HTTPURLResponse,
                  httpResponse.statusCode == 200 else {
                throw SCIMClientError.authenticationFailed
            }

            let tokenResponse = try JSONDecoder().decode(TokenResponse.self, from: data)
            accessToken = tokenResponse.accessToken

        } catch {
            throw SCIMClientError.authenticationFailed
        }
    }
}

/// Custom authentication provider for other authentication schemes
public struct CustomAuthenticationProvider: SCIMAuthenticationProvider {
    private let headersHandler: @Sendable () async throws -> [String: String]
    private let isValidHandler: @Sendable () async -> Bool
    private let refreshHandler: @Sendable () async throws -> Void

    public init(
        headers: @escaping @Sendable () async throws -> [String: String],
        isValid: @escaping @Sendable () async -> Bool = { true },
        refresh: @escaping @Sendable () async throws -> Void = { }
    ) {
        self.headersHandler = headers
        self.isValidHandler = isValid
        self.refreshHandler = refresh
    }

    public func authenticationHeaders() async throws -> [String: String] {
        try await headersHandler()
    }

    public var isValid: Bool {
        get async { await isValidHandler() }
    }

    public func refresh() async throws {
        try await refreshHandler()
    }
}

extension String {
    /// Percent-encoded for use as an application/x-www-form-urlencoded value.
    /// Only unreserved characters (RFC 3986 §2.3) are left unescaped.
    internal var formURLEncoded: String {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        return addingPercentEncoding(withAllowedCharacters: allowed) ?? self
    }
}

/// OAuth 2.0 token response
private struct TokenResponse: Codable {
    let accessToken: String
    let tokenType: String?
    let expiresIn: Int?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case tokenType = "token_type"
        case expiresIn = "expires_in"
        case refreshToken = "refresh_token"
    }
}
