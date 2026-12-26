import Foundation
import RVTestLaws
import Testing

@testable import RVDomain

/// Plan piece 4.0: the GraphQL operation reader.
@Suite("GraphQL operation reader")
struct GraphQLOperationReaderTests {
    static func body(_ query: String, variables: String? = nil, operationName: String? = nil) -> [UInt8] {
        var object = #"{"query":"# + EgressJSON.quote(query)
        if let variables { object += #","variables":"# + variables }
        if let operationName { object += #","operationName":"# + EgressJSON.quote(operationName) }
        return Array((object + "}").utf8)
    }

    static func summary(_ query: String, variables: String? = nil) throws -> GraphQLRequestSummary {
        try GraphQLRequestSummary.parse(body: body(query, variables: variables)).get()
    }

    @Test func readsAMutationAsGhSendsIt() throws {
        let query = """
            mutation PullRequestMerge($input: MergePullRequestInput!) {
              mergePullRequest(input: $input) { clientMutationId }
            }
            """
        let summary = try Self.summary(query, variables: #"{"input":{"pullRequestId":"PR_1","mergeMethod":"SQUASH"}}"#)
        #expect(summary.operations == [
            .init(
                type: .mutation, name: "PullRequestMerge",
                fields: [.init(name: "mergePullRequest", arguments: ["input": .variable("input")])],
                variables: summary.variables),
        ])
        #expect(summary.variables?["input"]?["mergeMethod"]?.string == "SQUASH")
    }

    @Test func aliasesDoNotHideTheField() throws {
        let summary = try Self.summary("mutation { harmless: mergePullRequest(input: {pullRequestId: \"x\"}) { clientMutationId } }")
        #expect(summary.mutationFields == ["mergePullRequest"])
    }

    @Test func shorthandIsAQuery() throws {
        let summary = try Self.summary("{ viewer { login } }")
        #expect(summary.operations == [.init(type: .query, name: nil, rootFields: ["viewer"])])
        #expect(summary.mutationFields.isEmpty)
    }

    @Test func wordsInStringsAndCommentsAreNotFields() throws {
        let query = """
            # mutation { deleteRef }
            query Q { search(query: "mutation { mergePullRequest }", type: ISSUE, first: 1) { issueCount } }
            """
        let summary = try Self.summary(query)
        #expect(summary.operations.map(\.type) == [.query])
        #expect(summary.operations[0].rootFields == ["search"])
    }

    @Test func blockStringsAreSkipped() throws {
        let summary = try Self.summary(#"mutation { addComment(input: {body: """ a "quoted" } mergePullRequest \""" """, subjectId: "1"}) { clientMutationId } }"#)
        #expect(summary.mutationFields == ["addComment"])
    }

    @Test func fragmentsAtTheRootAreResolved() throws {
        let query = """
            mutation M { ...Sneaky ... on Mutation { deleteRef(input: {refId: "x"}) { clientMutationId } } }
            fragment Sneaky on Mutation { m: mergePullRequest(input: {pullRequestId: "1"}) { clientMutationId } }
            """
        let summary = try Self.summary(query)
        #expect(summary.mutationFields == ["mergePullRequest", "deleteRef"])
    }

    @Test func anUndefinedSpreadIsFlagged() throws {
        let summary = try Self.summary("mutation { ...Elsewhere }")
        #expect(summary.operations[0].unresolvedSpread)
    }

    @Test func cyclicFragmentsAreBounded() {
        let query = "mutation { ...A } fragment A on Mutation { ...B } fragment B on Mutation { ...A }"
        #expect(GraphQLRequestSummary.parse(body: Self.body(query)) == .failure(.tooComplex))
    }

    /// Fifteen fragments that each spread the next ten times would read as
    /// 10^15 fields. Undefined leaves count too, though they add no field.
    @Test(arguments: ["x", "...Nowhere"])
    func fragmentFanOutIsBounded(leaf: String) throws {
        func query(levels: Int, spreads: Int) -> String {
            (0..<levels).reduce("mutation { ...F0 }") {
                $0 + " fragment F\($1) on Mutation { " + String(repeating: "...F\($1 + 1) ", count: spreads) + "}"
            } + " fragment F\(levels) on Mutation { \(leaf) }"
        }
        #expect(GraphQLRequestSummary.parse(query: query(levels: 15, spreads: 10)) == .failure(.tooComplex))
        #expect(try GraphQLRequestSummary.parse(query: query(levels: 3, spreads: 10)).get().count == 1)
    }

    @Test func deepInlineFragmentsAreBounded() {
        let deep = String(repeating: "...{", count: 60_000)
        #expect(GraphQLRequestSummary.parse(query: "{" + deep) == .failure(.tooComplex))
        #expect(GraphQLRequestSummary.parse(query: "mutation {" + deep) == .failure(.tooComplex))
        #expect(GraphQLRequestSummary.parse(query: "{ a } fragment F on Q {" + deep) == .failure(.tooComplex))
        #expect(GraphQLRequestSummary.parse(query: "{ ...{ ...{ a } } }").map(\.first?.rootFields) == .success(["a"]))
        func nested(_ levels: Int) -> String {
            "{" + String(repeating: "...{", count: levels) + "a" + String(repeating: "}", count: levels + 1)
        }
        #expect(GraphQLRequestSummary.parse(query: nested(16)).map(\.first?.rootFields) == .success(["a"]))
        #expect(GraphQLRequestSummary.parse(query: nested(17)) == .failure(.tooComplex))
    }

    @Test func everyOperationIsRead() throws {
        let summary = try Self.summary("query A { viewer { login } } mutation B { createRef(input: {}) { ref { id } } }")
        #expect(summary.operations.map(\.type) == [.query, .mutation])
        #expect(summary.mutationFields == ["createRef"])
    }

    @Test func batchedRequestsAreRead() throws {
        let body = Array(#"[{"query":"{ viewer { login } }"},{"query":"mutation { mergeBranch(input: {}) { clientMutationId } }"}]"#.utf8)
        #expect(try GraphQLRequestSummary.parse(body: body).get().mutationFields == ["mergeBranch"])
    }

    @Test func duplicateQueryKeysAreRefused() {
        let body = Array(#"{"query":"{ viewer { login } }","query":"mutation { mergeBranch(input: {}) { x } }"}"#.utf8)
        #expect(GraphQLRequestSummary.parse(body: body) == .failure(.notGraphQLJSON))
    }

    @Test(arguments: [
        #"{"query": 1}"#, #"[]"#, #"null"#, #"{"variables": {}}"#, "not json",
    ])
    func refusesNonGraphQLBodies(text: String) {
        #expect(GraphQLRequestSummary.parse(body: Array(text.utf8)) == .failure(.notGraphQLJSON))
    }

    @Test(arguments: [
        "mutation { a(", "mutation { }", "type Query { a: Int }", "mutation { a } }", "{ a(b: \"unterminated) }", "..",
    ])
    func refusesBadSyntax(query: String) {
        #expect(GraphQLRequestSummary.parse(body: Self.body(query)) == .failure(.syntax))
    }

    @Test func refusesHugeBodies() {
        let body = [UInt8](repeating: 0x20, count: GraphQLRequestSummary.maximumBodyBytes + 1)
        #expect(GraphQLRequestSummary.parse(body: body) == .failure(.tooLarge))
    }

    @Test func deepNestingIsBoundedNotRecursive() {
        let deep = String(repeating: "a { ", count: 5000) + "b" + String(repeating: " }", count: 5000)
        #expect(GraphQLRequestSummary.parse(body: Self.body("query { \(deep) }")) == .failure(.syntax))
        let fine = String(repeating: "a { ", count: 100) + "b" + String(repeating: " }", count: 100)
        #expect((try? Self.summary("query { \(fine) }"))?.operations.first?.rootFields == ["a"])
    }

    @Test func survivesMutatedQueries() {
        var generator = SplitMix64(seed: 42)
        let seed = Array("mutation M($i: X!) { a: mergePullRequest(input: $i) @skip(if: false) { b ...F } } fragment F on Y { c }".utf8)
        let alphabet = Array("{}()[]:.@$\"#\n ,!=|abcmutation".utf8)
        for _ in 0..<3000 {
            var bytes = seed
            for _ in 0..<(1 + Int(generator.next() % 5)) {
                let position = Int(generator.next() % UInt64(bytes.count))
                let byte = alphabet[Int(generator.next() % UInt64(alphabet.count))]
                if generator.next() % 2 == 0 { bytes[position] = byte } else { bytes.insert(byte, at: position) }
            }
            _ = GraphQLRequestSummary.parse(query: String(decoding: bytes, as: UTF8.self))
        }
    }

    @Test func readerKeepsArgumentsAndPerItemVariables() throws {
        let one = EgressJSON.quote("mutation { createRef(input: $x) { ref { id } } b: createRef(input: {name: \"n\"}) { ref { id } } }")
        let body = #"[{"query":"query { viewer { login } }","variables":{"x":1}},{"query":\#(one),"variables":{"x":2}}]"#
        let summary = try GraphQLRequestSummary.parse(body: Array(body.utf8)).get()
        #expect(summary.operations.count == 2)
        #expect(summary.operations[0].variables?["x"] == .number(1))
        #expect(summary.operations[1].variables?["x"] == .number(2))
        #expect(summary.operations[1].fields.map(\.name) == ["createRef", "createRef"])
        #expect(summary.operations[1].fields[0].arguments == ["input": .variable("x")])
        #expect(summary.operations[1].fields[1].arguments == ["input": .literal])
    }
}

/// Test helper: a JSON string literal.
enum EgressJSON {
    static func quote(_ text: String) -> String {
        String(decoding: try! JSONEncoder().encode(text), as: UTF8.self)
    }
}

extension GraphQLRequestSummary {
    /// Root fields of every mutation in the request: what these tests check.
    var mutationFields: [String] {
        operations.filter { $0.type == .mutation }.flatMap(\.rootFields)
    }
}
