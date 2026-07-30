import Testing
import Foundation
@testable import SwiftSCIM

@Suite struct SCIMValueParserTests {
    /// Every accepted document must parse to the same tree the `Codable`
    /// implementation produces. The fast parser exists purely for speed, so it
    /// must not diverge in behaviour.
    private func expectAgreesWithCodable(_ json: String, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let data = Data(json.utf8)
        let viaCodable = try JSONDecoder().decode(SCIMValue.self, from: data)
        let viaParser = try SCIMValue.parse(data)
        #expect(viaParser == viaCodable, "\(json)", sourceLocation: sourceLocation)
    }

    @Test func matchesCodableOnScalars() throws {
        for json in [
            "{}", "[]", "null", "true", "false", "0", "-1", "3.5", "-2.5e-3", "\"\"",
            "\"plain\"", "[1,2,3]", "[true,false,null]",
        ] {
            try expectAgreesWithCodable(json)
        }
    }

    /// The one place the fast parser deliberately differs from `JSONDecoder`.
    ///
    /// `JSONDecoder` accepts `1e3` as an `Int` because it round-trips exactly;
    /// this parser treats any number written with an exponent or a decimal
    /// point as a real. Nothing downstream can observe the difference —
    /// comparisons coerce both cases to `Double`, and re-encoding a whole-valued
    /// `Double` emits the same `1000` either way — but the choice is
    /// intentional rather than incidental.
    @Test func exponentNotationIsTreatedAsAReal() throws {
        #expect(try SCIMValue.parse(Data("1e3".utf8)) == .double(1000))
        #expect(try SCIMValue.parse(Data("1000".utf8)) == .int(1000))

        let encoded = try JSONEncoder().encode(SCIMValue.double(1000))
        #expect(String(decoding: encoded, as: UTF8.self) == "1000")
    }

    @Test func matchesCodableOnNestedDocuments() throws {
        try expectAgreesWithCodable(#"""
        {"schemas":["urn:ietf:params:scim:schemas:core:2.0:User"],
         "id":"1","userName":"jdoe","active":true,"score":4.25,"tags":[],
         "name":{"familyName":"Doe","givenName":"John","nested":{"deep":[1,{"x":null}]}},
         "emails":[{"value":"a@b.c","primary":true},{"value":"d@e.f","primary":false}]}
        """#)
    }

    @Test func matchesCodableOnEscapesAndUnicode() throws {
        try expectAgreesWithCodable(#"{"a":"quote\" backslash\\ slash\/ tab\t nl\n cr\r bs\b ff\f"}"#)
        try expectAgreesWithCodable(#"{"a":"\u0041\u00e9\u4e2d"}"#)
        try expectAgreesWithCodable(#"{"a":"emoji \ud83d\ude00 done"}"#)
        try expectAgreesWithCodable(#"{"k\ney":"value"}"#)
        try expectAgreesWithCodable(#"{"a":"Björn Ölmüller 日本語 🎉"}"#)
    }

    @Test func matchesCodableOnWhitespace() throws {
        try expectAgreesWithCodable("  {  \"a\" :  [ 1 , 2 ]  , \"b\"\t:\nnull  }  ")
    }

    @Test func booleansAreNotNumbers() throws {
        let value = try SCIMValue.parse(Data(#"{"a":true,"b":1,"c":1.0}"#.utf8))
        #expect(value["a"] == .bool(true))
        #expect(value["b"] == .int(1))
        #expect(value["c"] == .double(1.0))
    }

    @Test func integersStayIntegers() throws {
        let value = try SCIMValue.parse(Data(#"{"a":9007199254740993,"b":-42,"c":1e2}"#.utf8))
        #expect(value["a"] == .int(9_007_199_254_740_993))
        #expect(value["b"] == .int(-42))
        #expect(value["c"] == .double(100))
    }

    @Test func roundTripsThroughEncoding() throws {
        let json = #"""
        {"a":[1,2.5,"x",true,null,{"b":[]}],"c":{"d":"e"}}
        """#
        let parsed = try SCIMValue.parse(Data(json.utf8))
        let reencoded = try JSONEncoder().encode(parsed)
        #expect(try SCIMValue.parse(reencoded) == parsed)
    }

    @Test func malformedDocumentsAreRejected() {
        for json in [
            "", "{", "}", "[", "[1,", "{\"a\"}", "{\"a\":}", "{,}", "tru", "nul",
            "\"unterminated", "{\"a\":1}}", "[1] [2]", "{\"a\":1,}",
        ] {
            #expect(throws: SCIMServerError.self, "expected \(json) to be rejected") {
                try SCIMValue.parse(Data(json.utf8))
            }
        }
    }

    @Test func deeplyNestedJSONIsRejectedNotFatal() {
        let depth = 5_000
        let json = String(repeating: "[", count: depth) + String(repeating: "]", count: depth)
        #expect(throws: SCIMServerError.self) {
            try SCIMValue.parse(Data(json.utf8))
        }
    }

    @Test func realResourcesRoundTripThroughTheParser() throws {
        let user = SCIMUser(
            id: "1",
            externalId: "ext",
            meta: SCIMResourceMeta(resourceType: "User", created: Date(timeIntervalSince1970: 1)),
            userName: "jdoe",
            name: UserName(familyName: "Doe", givenName: "John"),
            displayName: "John \"JD\" Doe",
            active: true,
            emails: [SCIMMultiValuedAttribute(value: "a@b.c", type: "work", primary: true)],
            addresses: [UserAddress(streetAddress: "1 Main St", locality: "Springfield")],
            groups: [UserGroup(value: "g1", ref: "https://x/Groups/g1")]
        )

        let value = try SCIMValue(encoding: user)
        #expect(try value.decode(as: SCIMUser.self) == user)
    }
}
