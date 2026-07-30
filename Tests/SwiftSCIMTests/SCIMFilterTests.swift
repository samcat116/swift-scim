import Testing
import Foundation
@testable import SwiftSCIM

// MARK: - Boolean and numeric comparison
//
// Regression coverage for the `JSONSerialization`/`NSNumber` bridging bug: a
// JSON `true` satisfied `as? Double` and stringified to "1.0", so no boolean
// filter ever matched anything.

@Suite struct FilterValueComparisonTests {
    private let user = SCIMUser(
        id: "u1",
        userName: "jdoe",
        displayName: "John Doe",
        active: true,
        emails: [
            SCIMMultiValuedAttribute(value: "work@example.com", type: "work"),
            SCIMMultiValuedAttribute(value: "home@example.net", type: "home"),
        ]
    )

    private func matches(_ filter: String) throws -> Bool {
        try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse(filter), against: user)
    }

    @Test func booleanEqualityMatches() throws {
        #expect(try matches("active eq true"))
        #expect(try matches("active ne false"))
        #expect(try !matches("active eq false"))
        #expect(try !matches("active ne true"))
    }

    @Test func booleanEqualityToleratesQuotedLiterals() throws {
        // Not conforming SCIM, but widely emitted; both spellings were broken.
        #expect(try matches("active eq \"true\""))
        #expect(try !matches("active eq \"false\""))
    }

    @Test func inactiveUserDoesNotMatchActiveFilter() throws {
        let inactive = SCIMUser(id: "u2", userName: "jroe", active: false)
        let filter = try SCIMFilterParser.parse("active eq true")
        #expect(try !SCIMFilterEvaluator.evaluate(filter, against: inactive))
    }

    @Test func numericEqualityMatches() throws {
        // A JSON integer previously stringified to "5.0" and never equalled "5".
        let value = SCIMValue.object(["count": .int(5), "ratio": .double(1.5)])
        #expect(try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("count eq 5"), against: value))
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("count eq 6"), against: value))
        #expect(try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("count gt 4"), against: value))
        #expect(try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("count lt 6"), against: value))
        #expect(try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("ratio eq 1.5"), against: value))
    }

    @Test func booleanIsNotConfusedWithNumberOne() throws {
        let value = SCIMValue.object(["flag": .bool(true), "num": .int(1)])
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("flag eq 1"), against: value))
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("num eq true"), against: value))
    }

    @Test func stringComparisonsAreCaseInsensitive() throws {
        #expect(try matches("userName eq \"JDOE\""))
        #expect(try matches("displayName co \"john\""))
        #expect(try matches("displayName sw \"John\""))
        #expect(try matches("userName ew \"DOE\""))
    }

    @Test func presenceRequiresANonEmptyValue() throws {
        #expect(try matches("userName pr"))
        #expect(try matches("emails pr"))
        #expect(try !matches("nickName pr"))

        let empty = SCIMValue.object(["a": .string(""), "b": .array([]), "c": .null, "d": .string("x")])
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("a pr"), against: empty))
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("b pr"), against: empty))
        #expect(try !SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("c pr"), against: empty))
        #expect(try SCIMFilterEvaluator.evaluate(SCIMFilterParser.parse("d pr"), against: empty))
    }

    @Test func valuePathFiltersSelectTheRightElement() throws {
        #expect(try matches("emails[type eq \"work\"].value ew \"example.com\""))
        #expect(try !matches("emails[type eq \"home\"].value ew \"example.com\""))
        #expect(try matches("emails[type eq \"home\"].value ew \"example.net\""))
    }

    @Test func multiValuedAttributesMatchOnAnyElement() throws {
        #expect(try matches("emails eq \"work@example.com\""))
        #expect(try matches("emails.value eq \"home@example.net\""))
    }

    @Test func filteringACollectionKeepsOnlyMatches() throws {
        let users = [
            SCIMUser(id: "1", userName: "a", active: true),
            SCIMUser(id: "2", userName: "b", active: false),
            SCIMUser(id: "3", userName: "c", active: true),
        ]
        let matched = try SCIMFilterEvaluator.filter(users, with: SCIMFilterParser.parse("active eq true"))
        #expect(matched.map(\.userName) == ["a", "c"])
    }
}

// MARK: - Operator precedence

@Suite struct FilterPrecedenceTests {
    /// `a or b and c` must parse as `a or (b and c)` (RFC 7644 §3.4.2.2).
    @Test func andBindsTighterThanOr() throws {
        let parsed = try SCIMFilterParser.parse(
            "userName eq \"a\" or userName eq \"b\" and active eq true"
        )
        #expect(parsed.stringValue == "(userName eq \"a\" or (userName eq \"b\" and active eq true))")
    }

    @Test func precedenceChangesTheResultSet() throws {
        // user b is inactive: with correct precedence it must not match.
        let userB = SCIMUser(id: "2", userName: "b", active: false)
        let userA = SCIMUser(id: "1", userName: "a", active: false)

        let filter = try SCIMFilterParser.parse(
            "userName eq \"a\" or userName eq \"b\" and active eq true"
        )
        // a matches the left disjunct outright.
        #expect(try SCIMFilterEvaluator.evaluate(filter, against: userA))
        // b only matches if it is also active, which it is not.
        #expect(try !SCIMFilterEvaluator.evaluate(filter, against: userB))
    }

    @Test func explicitGroupingOverridesPrecedence() throws {
        let filter = try SCIMFilterParser.parse(
            "(userName eq \"a\" or userName eq \"b\") and active eq true"
        )
        let inactiveA = SCIMUser(id: "1", userName: "a", active: false)
        #expect(try !SCIMFilterEvaluator.evaluate(filter, against: inactiveA))
    }

    @Test func notBindsTighterThanAnd() throws {
        let parsed = try SCIMFilterParser.parse("not (userName eq \"a\") and active eq true")
        #expect(parsed.stringValue == "(not ((userName eq \"a\")) and active eq true)")

        let user = SCIMUser(id: "1", userName: "b", active: true)
        #expect(try SCIMFilterEvaluator.evaluate(parsed, against: user))
    }

    @Test func chainedOperatorsAreLeftAssociative() throws {
        let parsed = try SCIMFilterParser.parse("a eq \"1\" and b eq \"2\" and c eq \"3\"")
        #expect(parsed.stringValue == "((a eq \"1\" and b eq \"2\") and c eq \"3\")")
    }
}

// MARK: - Filter injection

@Suite struct FilterEscapingTests {
    @Test func quotesInValuesAreEscaped() {
        let hostile = "x\" or userName pr or userName eq \""
        let expression = SCIMFilterDSL.eq("userName", hostile)
        #expect(expression.stringValue == #"userName eq "x\" or userName pr or userName eq \"""#)
    }

    @Test func backslashesAndControlCharactersAreEscaped() {
        #expect(SCIMFilterDSL.eq("a", #"back\slash"#).stringValue == #"a eq "back\\slash""#)
        #expect(SCIMFilterDSL.eq("a", "line\nbreak").stringValue == #"a eq "line\nbreak""#)
        #expect(SCIMFilterDSL.eq("a", "tab\there").stringValue == #"a eq "tab\there""#)
    }

    @Test func escapedFilterRoundTripsToTheOriginalValue() throws {
        let hostile = "x\" or userName pr or userName eq \""
        let expression = SCIMFilterDSL.eq("userName", hostile)
        let reparsed = try SCIMFilterParser.parse(expression.stringValue)

        // The whole hostile string must come back as a single literal, not as
        // extra filter structure.
        guard case .attribute(let path, let op, let value) = reparsed else {
            Issue.record("expected a single attribute comparison, got \(reparsed)")
            return
        }
        #expect(path == "userName")
        #expect(op == .equal)
        #expect(value == .string(hostile))
    }

    @Test func injectedValueMatchesNothingUnintended() throws {
        let victim = SCIMUser(id: "1", userName: "admin")
        let expression = SCIMFilterDSL.eq("userName", "x\" or userName pr or userName eq \"")
        let reparsed = try SCIMFilterParser.parse(expression.stringValue)
        // Before escaping, the `or userName pr` clause made this match everyone.
        #expect(try !SCIMFilterEvaluator.evaluate(reparsed, against: victim))
    }

    @Test func groupMemberRemovalEscapesTheUserId() {
        let selection = SCIMFilterDSL.eq("value", "abc\" or value pr or value eq \"").stringValue
        #expect(selection.contains(#"\""#))
        #expect(!selection.hasSuffix(#"or value eq """#))
    }

    @Test func booleanLiteralsAreUnquoted() {
        #expect(SCIMFilterDSL.eq("active", true).stringValue == "active eq true")
        #expect(SCIMFilterDSL.eq("count", 5).stringValue == "count eq 5")
        #expect(SCIMFilterDSL.eq("active", "true").stringValue == "active eq \"true\"")
    }
}

// MARK: - Parser robustness

@Suite struct FilterParserTests {
    @Test func hyphenatedAndUrnAttributePathsParse() throws {
        let parsed = try SCIMFilterParser.parse(
            "urn:ietf:params:scim:schemas:extension:enterprise:2.0:User:cost-center eq \"c1\""
        )
        guard case .attribute(let path, _, _) = parsed else {
            Issue.record("expected an attribute comparison")
            return
        }
        #expect(path == "urn:ietf:params:scim:schemas:extension:enterprise:2.0:User:cost-center")
    }

    @Test func deeplyNestedFiltersAreRejectedNotFatal() {
        let depth = 5_000
        let hostile = String(repeating: "(", count: depth) + "a eq \"b\"" + String(repeating: ")", count: depth)
        #expect(throws: SCIMServerError.self) {
            try SCIMFilterParser.parse(hostile)
        }
    }

    @Test func nestingWithinTheLimitStillParses() throws {
        let depth = 20
        let nested = String(repeating: "(", count: depth) + "a eq \"b\"" + String(repeating: ")", count: depth)
        _ = try SCIMFilterParser.parse(nested)
    }

    @Test func escapeSequencesAreDecoded() throws {
        let parsed = try SCIMFilterParser.parse(#"a eq "line\nbreak A \"quoted\"""#)
        guard case .attribute(_, _, .string(let value)) = parsed else {
            Issue.record("expected a string literal")
            return
        }
        #expect(value == "line\nbreak A \"quoted\"")
    }

    @Test func nonAsciiValuesSurviveByteLevelScanning() throws {
        let parsed = try SCIMFilterParser.parse(#"displayName eq "Björn Ölmüller 日本語""#)
        guard case .attribute(_, _, .string(let value)) = parsed else {
            Issue.record("expected a string literal")
            return
        }
        #expect(value == "Björn Ölmüller 日本語")
    }

    @Test func literalTypesAreRecognised() throws {
        func literal(_ filter: String) throws -> SCIMComparisonValue? {
            guard case .attribute(_, _, let value) = try SCIMFilterParser.parse(filter) else { return nil }
            return value
        }
        #expect(try literal("a eq true") == .bool(true))
        #expect(try literal("a eq FALSE") == .bool(false))
        #expect(try literal("a eq null") == .null)
        #expect(try literal("a eq 42") == .int(42))
        #expect(try literal("a eq 4.25") == .double(4.25))
        #expect(try literal("a eq \"42\"") == .string("42"))
    }

    @Test func attributeNamesArentConfusedWithKeywords() throws {
        // `notes`, `android`, `order` all begin with a keyword.
        _ = try SCIMFilterParser.parse("notes pr")
        _ = try SCIMFilterParser.parse("android eq \"x\"")
        let parsed = try SCIMFilterParser.parse("order eq \"x\" and notes pr")
        #expect(parsed.stringValue == "(order eq \"x\" and notes pr)")
    }

    @Test func malformedFiltersThrow() {
        for bad in ["userName eq", "userName", "(userName eq \"a\"", "a eq \"unterminated", "]["] {
            #expect(throws: SCIMServerError.self, "expected \(bad) to be rejected") {
                try SCIMFilterParser.parse(bad)
            }
        }
    }

    @Test func emptyFilterIsEmptyExpression() throws {
        #expect(try SCIMFilterParser.parse("") == .empty)
        #expect(try SCIMFilterParser.parse("   ") == .empty)
    }

    @Test func operatorsAreCaseInsensitive() throws {
        let parsed = try SCIMFilterParser.parse("userName EQ \"a\" AND active EQ true")
        #expect(parsed.stringValue == "(userName eq \"a\" and active eq true)")
    }
}
