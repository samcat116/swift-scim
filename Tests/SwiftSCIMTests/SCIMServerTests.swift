import Testing
import Foundation
@testable import SwiftSCIM

// MARK: - SCIMValue

@Suite struct SCIMValueTests {
    @Test func jsonScalarsKeepTheirTypes() throws {
        let json = #"{"b":true,"i":5,"d":1.5,"s":"x","n":null,"a":[1,2],"o":{"k":"v"}}"#
        let value = try JSONDecoder().decode(SCIMValue.self, from: Data(json.utf8))

        #expect(value["b"] == .bool(true))
        #expect(value["i"] == .int(5))
        #expect(value["d"] == .double(1.5))
        #expect(value["s"] == .string("x"))
        #expect(value["n"] == .null)
        #expect(value["a"] == .array([.int(1), .int(2)]))
        #expect(value["o"] == .object(["k": .string("v")]))
    }

    @Test func booleanIsNotDecodedAsANumber() throws {
        let value = try JSONDecoder().decode(SCIMValue.self, from: Data(#"{"a":true}"#.utf8))
        #expect(value["a"] == .bool(true))
        #expect(value["a"] != .int(1))
    }

    @Test func resourceRoundTrips() throws {
        let user = SCIMUser(id: "1", userName: "jdoe", displayName: "J", active: true)
        let value = try SCIMValue(encoding: user)
        #expect(value["userName"] == .string("jdoe"))
        #expect(value["active"] == .bool(true))
        #expect(try value.decode(as: SCIMUser.self) == user)
    }

    @Test func decodingFailureIsAClientError() throws {
        let value = SCIMValue.object(["id": .string("1"), "schemas": .array([.string("x")])])

        do {
            _ = try value.decode(as: SCIMUser.self)
            Issue.record("expected decoding to fail for a user with no userName")
        } catch {
            // Typed throws: `error` is already a SCIMServerError.
            // 400, not 500, and the message names the attribute.
            #expect(error.statusCode == 400)
            #expect(error.errorResponse.detail?.contains("userName") == true)
        }
    }

    @Test func isSendableAcrossTasks() async {
        let value = SCIMValue.object(["a": .array([.int(1), .bool(false)])])
        let echoed = await Task { value }.value
        #expect(echoed == value)
    }
}

// MARK: - Patch application

@Suite struct PatchApplicatorTests {
    /// RFC 7644 section 3.5.2: only one value can be the primary one.
    @Test("A value that becomes primary takes over from the one that was", arguments: [
        SCIMPatchOperation(
            op: .add, path: "emails",
            value: .array([.object(["value": .string("b@x.com"), "primary": .boolean(true)])])),
        SCIMPatchOperation(
            op: .add, path: nil,
            value: .object([
                "emails": .array([.object(["value": .string("b@x.com"), "primary": .boolean(true)])])
            ])),
        SCIMPatchOperation(op: .replace, path: "emails[type eq \"home\"].primary", value: .boolean(true)),
    ])
    func newPrimary(operation: SCIMPatchOperation) throws {
        let user = SCIMUser(userName: "jdoe", emails: [
            SCIMMultiValuedAttribute(value: "a@x.com", type: "work", primary: true),
            SCIMMultiValuedAttribute(value: "h@x.com", type: "home"),
        ])
        let emails = try #require(try SCIMPatchApplicator.apply([operation], to: user).emails)
        #expect(emails.first { $0.value == "a@x.com" }?.primary == false)
        #expect(emails.filter { $0.primary == true }.map(\.value) == [operation.op == .add ? "b@x.com" : "h@x.com"])
    }

    @Test("A value that isn't primary leaves the primary one alone")
    func otherValue() throws {
        let user = SCIMUser(userName: "jdoe", emails: [
            SCIMMultiValuedAttribute(value: "a@x.com", type: "work", primary: true)
        ])
        let addition = SCIMPatchOperation(
            op: .add, path: "emails", value: .array([.object(["value": .string("b@x.com")])]))
        #expect(try SCIMPatchApplicator.apply([addition], to: user).emails?.map(\.primary) == [true, nil])
    }

    private let user = SCIMUser(
        id: "1",
        userName: "jdoe",
        displayName: "John",
        active: true,
        emails: [
            SCIMMultiValuedAttribute(value: "work@x.com", type: "work"),
            SCIMMultiValuedAttribute(value: "home@y.com", type: "home"),
        ]
    )

    @Test func replaceASimpleAttribute() throws {
        let patched = try SCIMPatchApplicator.apply(
            [.replace(path: "displayName", stringValue: "Jane")], to: user
        )
        #expect(patched.displayName == "Jane")
        #expect(patched.userName == "jdoe")
    }

    @Test func replaceABooleanAttribute() throws {
        let patched = try SCIMPatchApplicator.apply(
            [.replace(path: "active", boolValue: false)], to: user
        )
        #expect(patched.active == false)
    }

    @Test func addAppendsToAMultiValuedAttribute() throws {
        let patched = try SCIMPatchApplicator.apply([
            .add(path: "emails", value: .array([
                .object(["value": .string("other@z.com"), "type": .string("other")])
            ]))
        ], to: user)
        #expect(patched.emails?.count == 3)
        #expect(patched.emails?.last?.value == "other@z.com")
    }

    @Test func removeByValueSelectionFilter() throws {
        let patched = try SCIMPatchApplicator.apply(
            [.remove(path: "emails[type eq \"work\"]")], to: user
        )
        #expect(patched.emails?.count == 1)
        #expect(patched.emails?.first?.type == "home")
    }

    @Test func valueSelectionSupportsOperatorsBeyondEquals() throws {
        // The previous hand-rolled matcher understood only `eq`.
        let patched = try SCIMPatchApplicator.apply(
            [.remove(path: "emails[value ew \"y.com\"]")], to: user
        )
        #expect(patched.emails?.count == 1)
        #expect(patched.emails?.first?.value == "work@x.com")
    }

    @Test func valueSelectionHandlesQuotedValuesContainingSpaces() throws {
        let group = SCIMGroup(id: "g", displayName: "G", members: [
            GroupMember(value: "1", display: "Ada Lovelace"),
            GroupMember(value: "2", display: "Alan Turing"),
        ])
        let patched = try SCIMPatchApplicator.apply(
            [.remove(path: "members[display eq \"Ada Lovelace\"]")], to: group
        )
        #expect(patched.members?.count == 1)
        #expect(patched.members?.first?.value == "2")
    }

    @Test func setSubAttributeThroughAValueSelection() throws {
        let patched = try SCIMPatchApplicator.apply([
            .replace(path: "emails[type eq \"work\"].value", stringValue: "new@x.com")
        ], to: user)
        let work = patched.emails?.first { $0.type == "work" }
        #expect(work?.value == "new@x.com")
        #expect(patched.emails?.count == 2)
    }

    @Test func removingARequiredAttributeIsABadRequest() {
        // Previously surfaced as a raw DecodingError and became an HTTP 500.
        #expect(throws: SCIMServerError.self) {
            try SCIMPatchApplicator.apply([.remove(path: "userName")], to: user)
        }
    }

    @Test func valueSelectionMatchingNothingReportsNoTarget() {
        #expect(throws: SCIMServerError.self) {
            try SCIMPatchApplicator.apply(
                [.replace(path: "emails[type eq \"nope\"].value", stringValue: "x")], to: user
            )
        }
    }

    @Test func numbersDoNotAcquireAFractionalPart() throws {
        let value = try SCIMPatchApplicator.apply(
            [.replace(path: "count", numberValue: 3)],
            to: SCIMValue.object([:])
        )
        #expect(value["count"] == .int(3))
    }
}

// MARK: - Attribute projection

@Suite struct AttributeProjectorTests {
    private let user = SCIMUser(
        id: "1",
        userName: "jdoe",
        name: UserName(familyName: "Doe", givenName: "John"),
        displayName: "John Doe",
        password: "secret",
        emails: [SCIMMultiValuedAttribute(value: "a@b.c", type: "work")]
    )

    @Test func includeKeepsRequestedAndAlwaysReturnedAttributes() throws {
        // This previously threw for every SCIMUser, because dropping the
        // non-optional `userName` made the result undecodable.
        let projected = try SCIMAttributeProjector.include(attributes: ["displayName"], in: user)
        let object = try #require(projected.objectValue)

        #expect(object["displayName"] == .string("John Doe"))
        #expect(object["id"] == .string("1"))
        #expect(object["schemas"] != nil)
        #expect(object["meta"] == nil)
        #expect(object["password"] == nil)
        #expect(object["userName"] == nil)
    }

    @Test func includeSupportsNestedPaths() throws {
        let projected = try SCIMAttributeProjector.include(
            attributes: ["name.familyName"], in: user
        )
        let name = try #require(projected["name"]?.objectValue)
        #expect(name["familyName"] == .string("Doe"))
        #expect(name["givenName"] == nil)
    }

    @Test func includeDescendsIntoMultiValuedAttributes() throws {
        let projected = try SCIMAttributeProjector.include(attributes: ["emails.value"], in: user)
        let emails = try #require(projected["emails"]?.arrayValue)
        #expect(emails.first?["value"] == .string("a@b.c"))
        #expect(emails.first?["type"] == nil)
    }

    @Test func excludeRemovesAttributes() throws {
        let projected = try SCIMAttributeProjector.exclude(attributes: ["password"], from: user)
        #expect(projected["password"] == nil)
        #expect(projected["userName"] == .string("jdoe"))
    }

    @Test func excludeSupportsNestedPathsAndProtectsCoreAttributes() throws {
        let projected = try SCIMAttributeProjector.exclude(
            attributes: ["name.givenName", "id", "schemas"], from: user
        )
        #expect(projected["name"]?["givenName"] == nil)
        #expect(projected["name"]?["familyName"] == .string("Doe"))
        #expect(projected["id"] == .string("1"))
        #expect(projected["schemas"] != nil)
    }
}

@Suite struct AttributeNameTests {
    private static let enterprise = "urn:ietf:params:scim:schemas:extension:enterprise:2.0:User"
    private let value = SCIMValue.object([
        "schemas": .array([.string("urn:ietf:params:scim:schemas:core:2.0:User"), .string(enterprise)]),
        "id": .string("1"),
        "name": .object(["familyName": .string("Doe"), "givenName": .string("John")]),
        "userName": .string("jdoe"),
        "emails": .array([.object(["value": .string("a@b.c"), "type": .string("work")])]),
        enterprise: .object(["department": .string("eng"), "costCenter": .string("7")]),
    ])

    private func included(_ attributes: String...) -> [String: SCIMValue] {
        var object = SCIMAttributeProjector.include(attributes: attributes, in: value).objectValue ?? [:]
        object["schemas"] = nil
        object["id"] = nil
        return object
    }

    @Test func namesIgnoreCase() {
        #expect(included("USERNAME", "Name.FAMILYname") == [
            "userName": .string("jdoe"), "name": .object(["familyName": .string("Doe")]),
        ])
        #expect(SCIMAttributeProjector.exclude(attributes: ["username", "ID"], from: value)["userName"] == nil)
        #expect(SCIMAttributeProjector.exclude(attributes: ["username", "ID"], from: value)["id"] != nil)
    }

    @Test(arguments: [
        ["urn:ietf:params:scim:schemas:core:2.0:User", enterprise],
        [enterprise, "urn:ietf:params:scim:schemas:core:2.0:User"],
    ])
    func anExtensionWithoutValuesDoesNotNameCoreAttributes(schemas: [String]) {
        let value = SCIMValue.object([
            "schemas": .array(schemas.map { .string($0) }), "id": .string("1"), "displayName": .string("John"),
        ])
        let attribute = "\(Self.enterprise):displayName"
        #expect(SCIMAttributeProjector.include(attributes: [attribute], in: value)["displayName"] == nil)
        #expect(SCIMAttributeProjector.exclude(attributes: [attribute], from: value)["displayName"] != nil)
        let core = "urn:ietf:params:scim:schemas:core:2.0:User:displayName"
        #expect(SCIMAttributeProjector.include(attributes: [core], in: value)["displayName"] != nil)
        #expect(SCIMAttributeProjector.exclude(attributes: [core], from: value)["displayName"] == nil)
    }

    @Test func namesCanStartWithTheirSchema() {
        #expect(included("urn:ietf:params:scim:schemas:core:2.0:User:name.givenName") == [
            "name": .object(["givenName": .string("John")])
        ])
        #expect(included("\(Self.enterprise):department") == [
            Self.enterprise: .object(["department": .string("eng")])
        ])
        #expect(included(Self.enterprise) == [Self.enterprise: value[Self.enterprise]!])
    }

    @Test func unknownNamesSelectNothing() {
        #expect(included("nope", "urn:other:thing", "", ".").isEmpty)
    }

    @Test func aWholeAttributeWinsOverItsParts() {
        #expect(included("emails.value", "emails") == ["emails": value["emails"]!])
        #expect(included("name.familyName", "name.givenName") == ["name": value["name"]!])
    }
}

// MARK: - Path parsing

@Suite struct PathParserTests {
    @Test func valueSelectionOnANestedSegmentIsHonoured() throws {
        // The filter on a non-first segment used to be silently discarded.
        let parsed = try SCIMPathParser.parse("name.nicknames[type eq \"short\"]")
        #expect(parsed.segments.count == 2)
        guard case .indexedAttribute(let name, let filter) = parsed.segments[1] else {
            Issue.record("expected the trailing segment to keep its filter")
            return
        }
        #expect(name == "nicknames")
        #expect(filter == "type eq \"short\"")
    }

    @Test func bracketsInsideQuotedValuesDoNotUnbalance() throws {
        let parsed = try SCIMPathParser.parse(#"emails[display eq "a]b"]"#)
        guard case .indexedAttribute(_, let filter) = parsed.segments[0] else {
            Issue.record("expected an indexed attribute")
            return
        }
        #expect(filter == #"display eq "a]b""#)
    }

    @Test func malformedPathsThrow() {
        #expect(throws: SCIMServerError.self) { try SCIMPathParser.parse("emails[type eq \"work\"") }
        #expect(throws: SCIMServerError.self) { try SCIMPathParser.parse(".value") }
    }
}

// MARK: - Request processing

/// Holds one user, "1", at version `W/"1"`, and records what reaches it.
private actor StubUserHandler: SCIMResourceHandler {
    typealias Resource = SCIMUser
    static let endpoint = "Users"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:User"

    private(set) var changes = 0
    private(set) var lastQuery: SCIMServerQuery?

    private func user(id: String) -> SCIMUser {
        SCIMUser(
            id: id, meta: SCIMResourceMeta(resourceType: "User", version: "W/\"1\""), userName: "jdoe",
            displayName: "John")
    }

    func create(_ r: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser {
        changes += 1
        var created = r
        created.id = "2"
        return created
    }
    func get(id: String, context: SCIMRequestContext) async throws -> SCIMUser {
        guard id == "1" else { throw SCIMServerError.notFound(resourceType: "User", id: id) }
        return user(id: id)
    }
    func replace(id: String, with r: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser {
        changes += 1
        return r
    }
    func delete(id: String, context: SCIMRequestContext) async throws { changes += 1 }
    func search(query: SCIMServerQuery, context: SCIMRequestContext) async throws -> SCIMListResponse<SCIMUser> {
        lastQuery = query
        return SCIMListResponse(totalResults: 1, resources: [user(id: "1")])
    }
}

@Suite struct RequestProcessorTests {
    private let handler = StubUserHandler()

    private func makeProcessor() async -> SCIMRequestProcessor {
        let processor = SCIMRequestProcessor(
            configuration: .init(baseURL: URL(string: "https://x.test/scim/v2")!)
        )
        await processor.register(handler)
        return processor
    }

    private func send(
        _ method: SCIMHTTPMethod, _ path: String, query: [String: String] = [:],
        headers: [String: String] = [:], body: String? = nil
    ) async -> SCIMResponse {
        await makeProcessor().process(
            SCIMRequest(
                method: method, path: path, queryParameters: query, headers: headers,
                body: body.map { Data($0.utf8) }))
    }

    private func json(_ response: SCIMResponse) throws -> SCIMValue {
        try JSONDecoder().decode(SCIMValue.self, from: #require(response.body))
    }

    private static let user = #"{"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"userName":"jdoe"}"#
    private static let patch = #"""
        {"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
         "Operations":[{"op":"replace","path":"displayName","value":"Jane"}]}
        """#

    // MARK: Bodies

    @Test(arguments: [
        (SCIMHTTPMethod.POST, "/Users"), (.PUT, "/Users/1"), (.PATCH, "/Users/1"), (.POST, "/Users/.search"),
    ])
    func aBrokenBodyIsA400(method: SCIMHTTPMethod, path: String) async throws {
        for body in ["{", "", "nonsense", "{\"schemas\":["] {
            let response = await send(method, path, body: body)
            #expect(response.statusCode == 400, "\(body)")
            #expect(try json(response)["scimType"] == .string("invalidSyntax"), "\(body)")
        }
        let response = await send(method, path, body: #"{"schemas":7}"#)
        #expect(response.statusCode == 400)
        #expect(try json(response)["scimType"] == .string("invalidValue"))
        #expect(await handler.changes == 0)
    }

    @Test func aMissingAttributeIsNamed() async throws {
        let response = await send(.POST, "/Users", body: #"{"schemas":[]}"#)
        #expect(response.statusCode == 400)
        #expect(try json(response)["detail"]?.stringValue?.contains("userName") == true)
    }

    // MARK: Search

    @Test func searchReadsItsBody() async throws {
        let response = await send(
            .POST, "/Users/.search", query: ["filter": #"userName eq "ignored""#],
            body: #"""
                {"schemas":["urn:ietf:params:scim:api:messages:2.0:SearchRequest"],
                 "filter":"userName eq \"jdoe\"","attributes":["displayName"],"sortBy":"userName",
                 "sortOrder":"descending","startIndex":3,"count":2}
                """#)
        #expect(response.statusCode == 200)
        let query = try #require(await handler.lastQuery)
        #expect(query.filterString == #"userName eq "jdoe""#)
        #expect(query.sortBy == "userName")
        #expect(query.sortOrder == .descending)
        #expect(query.startIndex == 3)
        #expect(query.count == 2)
        let user = try #require(json(response)["Resources"]?.arrayValue?.first?.objectValue)
        #expect(Set(user.keys) == ["schemas", "id", "displayName"])
    }

    @Test func searchRefusesABadFilterAndOtherMethods() async throws {
        let bad = await send(
            .POST, "/Users/.search", body: #"{"schemas":[],"filter":"userName eq"}"#)
        #expect(bad.statusCode == 400)
        #expect(try json(bad)["scimType"] == .string("invalidFilter"))
        let get = await send(.GET, "/Users/.search")
        #expect(get.statusCode == 405)
        #expect(get.headers["Allow"] == "POST")
        #expect(await handler.lastQuery == nil)
    }

    // MARK: Methods

    @Test(arguments: ["/ServiceProviderConfig", "/ResourceTypes", "/Schemas"])
    func discoveryIsReadOnly(path: String) async throws {
        #expect(await send(.GET, path).statusCode == 200)
        #expect(await send(.GET, path, query: ["filter": "id pr"]).statusCode == 403)
        for method in [SCIMHTTPMethod.POST, .PUT, .PATCH, .DELETE] {
            let response = await send(method, path, body: "{}")
            #expect(response.statusCode == 405)
            #expect(response.headers["Allow"] == "GET")
        }
    }

    @Test func createTakesNoID() async {
        #expect(await send(.POST, "/Users/1", body: Self.user).statusCode == 405)
        #expect(await handler.changes == 0)
    }

    // MARK: Attributes

    @Test func everyAnswerKeepsToTheRequestedAttributes() async throws {
        let query = ["attributes": "displayName"]
        for (method, path, body) in [
            (SCIMHTTPMethod.GET, "/Users/1", nil), (.PATCH, "/Users/1", Self.patch), (.POST, "/Users", Self.user),
        ] {
            let object = try #require(json(await send(method, path, query: query, body: body)).objectValue)
            #expect(object["userName"] == nil)
            #expect(object["id"] != nil)
        }
        let list = try json(await send(.GET, "/Users", query: ["excludedAttributes": "displayName,meta"]))
        #expect(list["totalResults"] == .int(1))
        let user = try #require(list["Resources"]?.arrayValue?.first?.objectValue)
        #expect(Set(user.keys) == ["schemas", "id", "userName"])
    }

    // MARK: Versions

    @Test(arguments: [
        ("W/\"1\"", true), ("\"1\"", true), ("*", true), ("W/\"0\", W/\"1\"", true),
        ("W/\"2\"", false), ("\"1,2\"", false), ("", false),
    ])
    func changesNeedTheirVersion(ifMatch: String, isCurrent: Bool) async throws {
        for (method, body, success) in [
            (SCIMHTTPMethod.PUT, Self.user, 200), (.PATCH, Self.patch, 200), (.DELETE, nil, 204),
        ] {
            let before = await handler.changes
            let response = await send(method, "/Users/1", headers: ["If-Match": ifMatch], body: body)
            #expect(response.statusCode == (isCurrent ? success : 412))
            #expect(await handler.changes == before + (isCurrent ? 1 : 0))
        }
        let read = await send(.GET, "/Users/1", headers: ["if-none-match": ifMatch])
        #expect(read.statusCode == (isCurrent ? 304 : 200))
        #expect(read.headers["ETag"] == "W/\"1\"")
        #expect((read.body == nil) == isCurrent)
    }

    @Test func aMissingResourceIsA404WhateverTheVersion() async {
        #expect(await send(.DELETE, "/Users/9", headers: ["If-Match": "*"]).statusCode == 404)
    }

    @Test func patchThatBreaksTheResourceIsA400() async throws {
        let processor = await makeProcessor()
        let body = Data(#"""
        {"schemas":["urn:ietf:params:scim:api:messages:2.0:PatchOp"],
         "Operations":[{"op":"remove","path":"userName"}]}
        """#.utf8)

        let response = await processor.process(
            SCIMRequest(method: .PATCH, path: "/Users/1", body: body)
        )

        #expect(response.statusCode == 400)
        let error = try JSONDecoder().decode(SCIMErrorResponse.self, from: #require(response.body))
        #expect(error.scimType == "invalidValue")
        #expect(error.detail?.contains("userName") == true)
    }

    @Test func malformedFilterIsA400() async throws {
        let processor = await makeProcessor()
        let response = await processor.process(
            SCIMRequest(method: .GET, path: "/Users", queryParameters: ["filter": "userName eq"])
        )
        #expect(response.statusCode == 400)
        let error = try JSONDecoder().decode(SCIMErrorResponse.self, from: #require(response.body))
        #expect(error.scimType == "invalidFilter")
    }

    @Test func hostileFilterDoesNotCrashTheProcessor() async {
        let processor = await makeProcessor()
        let hostile = String(repeating: "(", count: 5_000) + "a eq \"b\""
        let response = await processor.process(
            SCIMRequest(method: .GET, path: "/Users", queryParameters: ["filter": hostile])
        )
        #expect(response.statusCode == 400)
    }
}

// MARK: - Date handling

@Suite struct DateFormatTests {
    @Test func parsesEveryRFC3339SpellingSCIMServersEmit() throws {
        let expected = SCIMDateFormat.date(from: "2026-03-21T12:34:56Z")
        #expect(expected != nil)
        #expect(SCIMDateFormat.date(from: "2026-03-21T12:34:56.789Z") != nil)
        #expect(SCIMDateFormat.date(from: "2026-03-21T12:34:56+01:00") != nil)
        #expect(SCIMDateFormat.date(from: "2026-03-21T12:34:56.789+01:00") != nil)
        #expect(SCIMDateFormat.date(from: "not a date") == nil)
        #expect(SCIMDateFormat.date(from: "") == nil)
    }

    @Test func roundTripsThroughTheCodingStrategies() throws {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .scimISO8601
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .scimISO8601

        let meta = SCIMResourceMeta(
            resourceType: "User",
            created: Date(timeIntervalSince1970: 1_234_567_890),
            lastModified: Date(timeIntervalSince1970: 1_234_567_890)
        )
        let decoded = try decoder.decode(SCIMResourceMeta.self, from: encoder.encode(meta))
        #expect(decoded == meta)
    }

    @Test func serverDecoderAcceptsFractionalSeconds() throws {
        let json = #"""
        {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],"id":"1","userName":"a",
         "meta":{"created":"2026-03-21T12:34:56.789Z"}}
        """#
        let user = try SCIMRequest.defaultDecoder.decode(SCIMUser.self, from: Data(json.utf8))
        #expect(user.meta?.created != nil)
    }
}

// MARK: - Model conformances

@Suite struct ModelConformanceTests {
    @Test func resourcesAreEquatableAndHashable() {
        let a = SCIMUser(id: "1", userName: "jdoe", emails: [
            SCIMMultiValuedAttribute(value: "a@b.c", type: "work")
        ])
        let b = SCIMUser(id: "1", userName: "jdoe", emails: [
            SCIMMultiValuedAttribute(value: "a@b.c", type: "work")
        ])
        let c = SCIMUser(id: "1", userName: "other")

        #expect(a == b)
        #expect(a != c)
        #expect(Set([a, b, c]).count == 2)
    }

    @Test func idAndMetaAreMutable() {
        var user = SCIMUser(userName: "jdoe")
        user.id = "assigned"
        user.meta = SCIMResourceMeta(resourceType: "User")
        #expect(user.id == "assigned")
        #expect(user.meta?.resourceType == "User")
    }
}
