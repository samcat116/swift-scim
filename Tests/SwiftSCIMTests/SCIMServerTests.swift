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

private struct StubUserHandler: SCIMResourceHandler {
    typealias Resource = SCIMUser
    static let endpoint = "Users"
    static let schemaURI = "urn:ietf:params:scim:schemas:core:2.0:User"

    func create(_ r: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser { r }
    func get(id: String, context: SCIMRequestContext) async throws -> SCIMUser {
        SCIMUser(id: id, userName: "jdoe", displayName: "John")
    }
    func replace(id: String, with r: SCIMUser, context: SCIMRequestContext) async throws -> SCIMUser { r }
    func delete(id: String, context: SCIMRequestContext) async throws {}
    func search(query: SCIMServerQuery, context: SCIMRequestContext) async throws -> SCIMListResponse<SCIMUser> {
        SCIMListResponse(totalResults: 0, resources: [])
    }
}

@Suite struct RequestProcessorTests {
    private func makeProcessor() async -> SCIMRequestProcessor {
        let processor = SCIMRequestProcessor(
            configuration: .init(baseURL: URL(string: "https://x.test/scim/v2")!)
        )
        await processor.register(StubUserHandler())
        return processor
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
