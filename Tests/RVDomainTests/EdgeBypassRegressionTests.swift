import Foundation
import Testing

@testable import RVDomain

/// Review findings on PR #692: each test is a bypass that passed before the fix.
@Suite("Edge rule bypass regressions")
struct EdgeBypassRegressionTests {
    static let scope = GitHubEdgeRulesTests.scope
    static let a = GitReceivePackRequestTests.a
    static let b = GitReceivePackRequestTests.b

    static func isPass(_ verdict: EdgeVerdict) -> Bool { GitHubEdgeRulesTests.isPass(verdict) }

    static func graphQL(rawBody: String, scope: GitHubEdgeScope = scope) -> EdgeVerdict {
        let request = GitHubEdgeRequest.classify(host: "api.github.com", method: "POST", path: "/graphql", body: Array(rawBody.utf8))!
        return GitHubEdgeRules.verdict(request, scope: scope)
    }

    static func commitVars(_ name: String, branch: String) -> String {
        #""\#(name)":{"branch":{"branchName":"\#(branch)","repositoryNameWithOwner":"chris/rv"},"fileChanges":{"additions":[{"path":"src/a.swift","contents":""}]}}"#
    }

    // MARK: 1. GraphQL arguments, not a variable named `input`

    @Test func commitOnBranchReadsTheVariableTheArgumentNames() {
        let query = "mutation($x: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $x) { commit { url } } }"
        let variables = "{" + Self.commitVars("x", branch: "main") + "," + Self.commitVars("input", branch: "feature") + "}"
        #expect(GitHubEdgeRulesTests.graphQL(query, variables: variables).ask != nil)
        // The same shape aimed at a feature branch passes.
        let feature = "{" + Self.commitVars("x", branch: "feature") + "," + Self.commitVars("input", branch: "main") + "}"
        #expect(Self.isPass(GitHubEdgeRulesTests.graphQL(query, variables: feature)))
    }

    @Test func createRefReadsTheVariableTheArgumentNames() {
        let query = "mutation($r: CreateRefInput!) { createRef(input: $r) { ref { id } } }"
        let variables = #"{"r":{"name":"refs/tags/v9","oid":"x","repositoryId":"R"},"input":{"name":"refs/heads/f","oid":"x","repositoryId":"R"}}"#
        #expect(GitHubEdgeRulesTests.graphQL(query, variables: variables).ask != nil)
    }

    @Test func inlineLiteralInputWithADecoyVariableAsks() {
        let query = #"mutation { createCommitOnBranch(input: {branch: {branchName: "main", repositoryNameWithOwner: "chris/rv"}, expectedHeadOid: "x", message: {headline: "m"}}) { commit { url } } }"#
        let variables = "{" + Self.commitVars("input", branch: "feature") + "}"
        #expect(GitHubEdgeRulesTests.graphQL(query, variables: variables).ask != nil)
        let ref = #"mutation { createRef(input: {name: "refs/tags/v1", oid: "x", repositoryId: "R"}) { ref { id } } }"#
        #expect(GitHubEdgeRulesTests.graphQL(ref, variables: #"{"input":{"name":"refs/heads/f"}}"#).ask != nil)
    }

    @Test func extraArgumentsOrUndefinedVariablesAsk() {
        let query = "mutation($x: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $x) { commit { url } } }"
        #expect(GitHubEdgeRulesTests.graphQL(query, variables: "{" + Self.commitVars("input", branch: "feature") + "}").ask != nil)
        let extra = "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input, other: 1) { commit { url } } }"
        #expect(GitHubEdgeRulesTests.graphQL(extra, variables: "{" + Self.commitVars("input", branch: "feature") + "}").ask != nil)
    }

    @Test func batchedRequestsReadEachItemsOwnVariables() {
        let harmless = EgressJSON.quote("query { viewer { login } }")
        let commit = EgressJSON.quote("mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { url } } }")
        let body = #"[{"query":\#(harmless),"variables":{\#(Self.commitVars("input", branch: "feature"))}},"#
            + #"{"query":\#(commit),"variables":{\#(Self.commitVars("input", branch: "main"))}}]"#
        #expect(Self.graphQL(rawBody: body).ask != nil)
        // Second item has no variables at all: unreadable, so it asks.
        let missing = #"[{"query":\#(harmless),"variables":{\#(Self.commitVars("input", branch: "feature"))}},{"query":\#(commit)}]"#
        #expect(Self.graphQL(rawBody: missing).ask != nil)
    }

    // MARK: 2. push certificates

    static func certificate(_ commandPackets: [String]) -> [UInt8] {
        var body = GitReceivePackRequestTests.pkt("push-cert\0 report-status push-cert=1234\n")
        for line in ["certificate version 0.1", "pusher A <a@b> 1 +0000", "pushee https://github.com/chris/rv", "nonce 1", ""] {
            body += GitReceivePackRequestTests.pkt(line + "\n")
        }
        for packet in commandPackets { body += GitReceivePackRequestTests.pkt(packet) }
        body += GitReceivePackRequestTests.pkt("-----BEGIN PGP SIGNATURE-----\n") + GitReceivePackRequestTests.pkt("xyz\n")
        body += GitReceivePackRequestTests.pkt("-----END PGP SIGNATURE-----\n") + GitReceivePackRequestTests.pkt("push-cert-end\n")
        return body + Array("0000".utf8)
    }

    @Test func certificateLinesSplitOnNewlinesLikeGit() {
        let first = "\(Self.a) \(Self.b) refs/heads/feature\n"
        let packet = "\(Self.a) \(Self.b) refs/heads/other\n\(Self.a) \(Self.b) refs/heads/main\n"
        switch GitReceivePackRequest.parse(Self.certificate([first, packet])) {
        case .success(let request):
            #expect(request.updates.map(\.ref) == ["refs/heads/feature", "refs/heads/other", "refs/heads/main"])
        case .failure:
            break  // refusing is also safe
        }
        let request = GitHubEdgeRequest.classify(
            host: "github.com", method: "POST", path: "/chris/rv.git/git-receive-pack", body: Self.certificate([first, packet]))!
        let verdict = GitHubEdgeRules.verdict(request, scope: Self.scope)
        #expect(verdict.isStop || verdict.ask?.summary.contains("push to main") == true)
    }

    @Test func certificateRefusesAnyLineThatIsNotACommand() {
        let junk = Self.certificate(["\(Self.a) \(Self.b) refs/heads/feature\n", "not a command\n"])
        #expect(GitReceivePackRequest.parse(junk) == .failure(.badCommand))
    }

    @Test func signedPushesAlwaysAsk() {
        let body = Self.certificate(["\(Self.a) \(Self.b) refs/heads/feature\n"])
        let request = GitHubEdgeRequest.classify(host: "github.com", method: "POST", path: "/chris/rv.git/git-receive-pack", body: body)!
        #expect(GitHubEdgeRules.verdict(request, scope: Self.scope).ask != nil)
    }

    @Test func uppercaseHexIsReadAndNormalized() throws {
        let upper = String(repeating: "A", count: 40), upperB = String(repeating: "B", count: 40)
        let request = try GitReceivePackRequest.parse(GitReceivePackRequestTests.body(["\(upper) \(upperB) refs/heads/main"])).get()
        #expect(request.updates.first?.old.hex == Self.a)
        let cert = try GitReceivePackRequest.parse(Self.certificate(["\(upper) \(upperB) refs/heads/main\n"])).get()
        #expect(cert.updates.map(\.ref) == ["refs/heads/main"])
    }

    @Test func plainCommandWithAnEmbeddedNewlineIsRefused() {
        var body = GitReceivePackRequestTests.pkt(
            "\(Self.a) \(Self.b) refs/heads/feature\n\(Self.a) \(Self.b) refs/heads/main\0 report-status\n")
        body += Array("0000".utf8)
        #expect(GitReceivePackRequest.parse(body) == .failure(.badCommand))
    }

    // MARK: 3. publish guard reads the decoded path

    @Test(arguments: [
        ("upload.pypi.org", "POST", "/%6cegacy/", "ask"),
        ("upload.pypi.org", "POST", "/%4CEGACY/", "ask"),
        ("upload.pypi.org", "POST", "/%256cegacy/", "ask"),
        ("upload.pypi.org", "POST", "/%zzlegacy/", "ask"),
        ("ghcr.io", "PUT", "/v2/x/%6danifests/t", "ask"),
        ("ghcr.io", "PUT", "/v2/x%2fy/manifests/t", "ask"),
        ("rubygems.org", "POST", "/api/v1/gems.json", "ask"),
        ("rubygems.org", "POST", "/api/v1/gems/", "ask"),
        ("rubygems.org", "DELETE", "/api/v1/gems/yank.json", "ask"),
        ("rubygems.org", "POST", "/api/v1/gems/rails/owners.json", "ask"),
        ("rubygems.org", "GET", "/api/v1/%61pi_key", "stop"),
        ("crates.io", "PUT", "/api/v1/crates/%6eew", "ask"),
        ("registry.npmjs.org", "PUT", "/@scope%2fpkg", "ask"),
        ("registry.npmjs.org", "GET", "/@scope%2fpkg", "pass"),
        ("registry.npmjs.org", "POST", "/-/npm/v1/%74okens", "stop"),
        ("ghcr.io", "POST", "/v2/chris/app/blobs/uploads/", "pass"),
        ("rubygems.org", "GET", "/api/v1/gems/rails.json", "pass"),
    ])
    func publishGuardDecodesOnce(host: String, method: String, path: String, expected: String) {
        #expect(PublishAndCloudEdgeTests.kind(PublishGuard.verdict(host: host, method: method, path: path)) == expected)
    }

    // MARK: 4. /repositories/{id}

    @Test func repositoriesByIDWritesAsk() {
        #expect(GitHubEdgeRulesTests.rest("PUT", "/repositories/123/pulls/1/merge").ask != nil)
        #expect(GitHubEdgeRulesTests.rest("DELETE", "/repositories/123").ask != nil)
        #expect(Self.isPass(GitHubEdgeRulesTests.rest("GET", "/repositories/123/pulls/1")))
    }

    // MARK: 5. AWS operation name

    @Test func awsQueryProtocolBodyWinsOverTheTargetHeader() {
        let form = "application/x-www-form-urlencoded"
        let disguised = AWSEdgeCall(
            service: "ec2", method: "POST", path: "/", target: "x.DescribeInstances", contentType: form,
            body: Array("Action=TerminateInstances&InstanceId.1=i-1".utf8))
        #expect(AWSEdgeRules.verdict(disguised).ask != nil)
        // Query protocol services ignore the header: no Action is a write.
        let headerOnly = AWSEdgeCall(service: "ec2", method: "POST", path: "/", target: "x.DescribeInstances")
        #expect(AWSEdgeRules.verdict(headerOnly).ask != nil)
        // Query string and body disagree.
        let split = AWSEdgeCall(
            service: "ec2", method: "POST", path: "/", query: "Action=DescribeInstances", contentType: form,
            body: Array("Action=TerminateInstances".utf8))
        #expect(AWSEdgeRules.verdict(split).ask != nil)
        // Two Action values in one place.
        let twice = AWSEdgeCall(service: "ec2", method: "GET", path: "/", query: "Action=DescribeInstances&Action=TerminateInstances")
        #expect(AWSEdgeRules.verdict(twice).ask != nil)
        // A JSON service with a disagreeing form body asks too.
        let json = AWSEdgeCall(
            service: "dynamodb", method: "POST", path: "/", target: "DynamoDB_20120810.GetItem", contentType: form,
            body: Array("Action=DeleteTable".utf8))
        #expect(AWSEdgeRules.verdict(json).ask != nil)
        // Agreeing reads still pass.
        let agree = AWSEdgeCall(
            service: "ec2", method: "POST", path: "/", target: "x.DescribeInstances", contentType: form,
            body: Array("Action=DescribeInstances".utf8))
        #expect(Self.isPass(AWSEdgeRules.verdict(agree)))
    }

    @Test(arguments: [
        ("ec2", "GET", "/", "%41ction=TerminateInstances&InstanceId.1=i-1", nil, "ask"),
        ("ec2", "GET", "/", "Action=DescribeInstances&%41ctio%6E=TerminateInstances", nil, "ask"),
        ("ec2", "GET", "/", "Action=DescribeInstances&Act%ion=TerminateInstances", nil, "ask"),
        ("ec2", "GET", "/", "%zz=1", nil, "ask"),
        ("ec2", "GET", "/", "action=TerminateInstances", nil, "ask"),
        ("ec2", "GET", "/", "%41ction=Describe%49nstances", nil, "pass"),
        ("sqs", "GET", "/123/queue", "Action=GetQueueAttributes", nil, "pass"),
        // A REST service ignores the name; it must not cover for the method.
        ("s3", "DELETE", "/bucket/key", "Action=GetObject", nil, "ask"),
        ("s3", "POST", "/", "delete&Action=GetObject", nil, "ask"),
        ("lambda", "DELETE", "/2015-03-31/functions/f", "", "x.GetFunction", "ask"),
        ("execute-api", "POST", "/", "", "x.GetThing", "ask"),
        ("s3", "GET", "/bucket", "Action=GetObject&prefix=a%2Fb", nil, "pass"),
        ("dynamodb", "POST", "/", "", "DynamoDB_20120810.GetItem", "pass"),
        // The header sent twice, or beside an `Action` it disagrees with.
        ("dynamodb", "POST", "/", "", "DynamoDB_20120810.DeleteTable, DynamoDB_20120810.GetItem", "ask"),
        ("monitoring", "POST", "/", "Action=DescribeAlarms", "GraniteServiceVersion20100801.DeleteAlarms", "ask"),
        // The path names the operation here, not the parameter.
        ("monitoring", "POST", "/service/GraniteServiceVersion20100801/operation/DeleteAlarms", "Action=DescribeAlarms", nil, "ask"),
        ("s3", "POST", "/bucket", "delete&select", nil, "ask"),
        ("s3", "POST", "/bucket/key", "select=&select-type=2&x-id=SelectObjectContent", nil, "pass"),
    ])
    func awsNamesCannotHideAWrite(
        service: String, method: String, path: String, query: String, target: String?, expected: String
    ) {
        let call = AWSEdgeCall(service: service, method: method, path: path, query: query, target: target)
        #expect(PublishAndCloudEdgeTests.kind(AWSEdgeRules.verdict(call)) == expected)
    }

    /// A body's `Action` counts whatever its type says, and one rv can't read asks.
    @Test(arguments: [
        ("text/plain", "Action=TerminateInstances", false, "ask"),
        ("text/plain, application/x-www-form-urlencoded", "Action=TerminateInstances", false, "ask"),
        ("application/x-www-form-urlencoded", "\u{1F}gzipped", true, "ask"),
        ("application/x-www-form-urlencoded", "Action=DescribeInstances", false, "pass"),
    ])
    func awsBodiesCannotHideAWrite(type: String, body: String, isEncoded: Bool, expected: String) {
        let call = AWSEdgeCall(
            service: "ec2", method: "POST", path: "/", query: "Action=DescribeInstances", contentType: type,
            body: Array(body.utf8), isBodyEncoded: isEncoded)
        #expect(PublishAndCloudEdgeTests.kind(AWSEdgeRules.verdict(call)) == expected)
    }

    // MARK: 6. unknown origin

    @Test func unknownOriginMakesEveryWriteForeign() {
        let unknown = GitHubEdgeScope(repository: nil)
        let rest = GitHubEdgeRequest.classify(
            host: "api.github.com", method: "POST", path: "/repos/someone/else/issues", body: Array("{}".utf8))!
        #expect(GitHubEdgeRules.verdict(rest, scope: unknown).ask != nil)
        let push = GitHubEdgeRequest.classify(
            host: "github.com", method: "POST", path: "/someone/else.git/git-receive-pack",
            body: GitReceivePackRequestTests.body(["\(Self.a) \(Self.b) refs/heads/feature"]))!
        #expect(GitHubEdgeRules.verdict(push, scope: unknown).ask != nil)
        let read = GitHubEdgeRequest.classify(host: "api.github.com", method: "GET", path: "/repos/someone/else", body: [UInt8]())!
        #expect(Self.isPass(GitHubEdgeRules.verdict(read, scope: unknown)))
    }
}
