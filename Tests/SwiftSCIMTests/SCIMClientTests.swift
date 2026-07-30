import Testing
import Foundation
@testable import SwiftSCIM

#if canImport(Darwin)

/// A `SCIMSearchResponse` returned from the client must be able to cross an
/// isolation boundary. Under the previous `AnyCodable` design this function did
/// not compile at all: "non-Sendable 'SCIMSearchResponse'-typed result can not
/// be returned from actor-isolated instance method 'search'".
private func requireSearchResponseIsSendable(_ client: SCIMClient) async throws -> Int {
    let response = try await client.search(SCIMSearchRequest(filter: "userName pr"))
    return await Task { response.totalResults }.value
}

/// All network tests share the global `MockURLProtocol.handler`, so they must
/// live in a single serialized suite — separate suites run concurrently and
/// would clobber each other's stubbed responses.
@Suite(.serialized) struct SCIMClientNetworkTests {
    func makeClient() -> SCIMClient {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockURLProtocol.self]
        return SCIMClient(
            baseURL: URL(string: "https://api.example.com/scim/v2")!,
            httpClient: URLSession(configuration: configuration)
        )
    }

    private func respond(
        _ body: @escaping @Sendable (URLRequest) -> (Int, Data)
    ) {
        MockURLProtocol.handler = { request in
            let (status, data) = body(request)
            let response = HTTPURLResponse(
                url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil
            )!
            return (response, data)
        }
    }

    // MARK: Path construction

    @Test func resourceIdsCannotEscapeTheBasePath() async {
        respond { _ in (200, Data("{}".utf8)) }
        await #expect(throws: SCIMClientError.self) {
            _ = try await makeClient().getUser(id: "../../admin")
        }
    }

    @Test func resourceIdsArePercentEncoded() async throws {
        let recorded = RecordedURL()
        respond { request in
            recorded.set(request.url)
            return (200, Data(#"{"schemas":["u"],"id":"a b","userName":"x"}"#.utf8))
        }

        _ = try? await makeClient().getUser(id: "a b/c")
        let url = try #require(recorded.value)
        // The space is escaped and the embedded slash does not create a segment.
        #expect(url.absoluteString.contains("a%20b%2Fc"))
    }

    @Test func schemaURIsAreNotDoubleEncoded() async throws {
        let recorded = RecordedURL()
        respond { request in
            recorded.set(request.url)
            return (200, Data(#"{"schemas":["s"],"id":"urn:x","name":"n","attributes":[]}"#.utf8))
        }

        _ = try? await makeClient().getSchema(id: "urn:ietf:params:scim:schemas:core:2.0:User")
        let url = try #require(recorded.value)
        // Previously produced urn%253A… — a percent-encoded percent sign.
        #expect(!url.absoluteString.contains("%25"))
        #expect(url.absoluteString.hasSuffix("urn:ietf:params:scim:schemas:core:2.0:User"))
    }

    // MARK: Search

    @Test func searchResponseCrossesIsolationBoundaries() async throws {
        respond { _ in
            (200, Data(#"""
            {"schemas":["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
             "totalResults":1,"Resources":[
               {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],
                "id":"1","userName":"jdoe","department":"eng"}]}
            """#.utf8))
        }

        let total = try await requireSearchResponseIsSendable(makeClient())
        #expect(total == 1)
    }

    @Test func genericResourceRetainsUnknownAttributes() async throws {
        respond { _ in
            (200, Data(#"""
            {"schemas":["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
             "totalResults":1,"Resources":[
               {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],
                "id":"1","userName":"jdoe","department":"eng","level":7,"remote":true}]}
            """#.utf8))
        }

        let response = try await makeClient().search(SCIMSearchRequest())
        let resource = try #require(response.Resources.first)
        #expect(resource.additionalProperties["department"] == .string("eng"))
        #expect(resource.additionalProperties["level"] == .int(7))
        #expect(resource.additionalProperties["remote"] == .bool(true))

        let user = try resource.decode(as: SCIMUser.self)
        #expect(user.userName == "jdoe")
    }

    // MARK: Pagination

    @Test func usersSequenceWalksEveryPage() async throws {
        let total = 250
        respond { request in
            let items = URLComponents(url: request.url!, resolvingAgainstBaseURL: false)?.queryItems
            let start = Int(items?.first { $0.name == "startIndex" }?.value ?? "1") ?? 1
            let count = Int(items?.first { $0.name == "count" }?.value ?? "100") ?? 100

            let upper = min(start + count - 1, total)
            let resources = start > total ? [] : (start...upper).map {
                #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"\#($0)","userName":"u\#($0)"}"#
            }
            return (200, Data(#"""
            {"schemas":["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
             "totalResults":\#(total),"Resources":[\#(resources.joined(separator: ","))]}
            """#.utf8))
        }

        var seen: [String] = []
        for try await user in makeClient().users(pageSize: 100) {
            seen.append(user.userName)
        }

        #expect(seen.count == total)
        #expect(seen.first == "u1")
        #expect(seen.last == "u250")
        #expect(Set(seen).count == total)
    }

    @Test func usersSequenceStopsOnAnEmptyPage() async throws {
        respond { _ in
            (200, Data(#"""
            {"schemas":["urn:ietf:params:scim:api:messages:2.0:ListResponse"],
             "totalResults":9999,"Resources":[]}
            """#.utf8))
        }

        var count = 0
        for try await _ in makeClient().users() { count += 1 }
        #expect(count == 0)
    }

    @Test func usersSequencePropagatesErrors() async {
        respond { _ in (500, Data()) }

        await #expect(throws: SCIMClientError.self) {
            for try await _ in makeClient().users() {}
        }
    }
}

/// Small `Sendable` box so the mock handler can report back the URL it saw.
private final class RecordedURL: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: URL?

    func set(_ url: URL?) {
        lock.lock(); defer { lock.unlock() }
        stored = url
    }

    var value: URL? {
        lock.lock(); defer { lock.unlock() }
        return stored
    }
}

#endif
