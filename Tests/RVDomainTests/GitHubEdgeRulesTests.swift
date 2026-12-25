import Foundation
import Testing

@testable import RVDomain

/// Plan pieces 4.1-4.3: three verdicts and the one GitHub rule table.
@Suite("GitHub edge rules")
struct GitHubEdgeRulesTests {
    static let scope = GitHubEdgeScope(repository: GitHubRepository(owner: "Chris", name: "rv"), defaultBranch: "trunk")
    static let a = GitReceivePackRequestTests.a
    static let b = GitReceivePackRequestTests.b
    static let zero = GitReceivePackRequestTests.zero

    static func push(_ lines: [String], repo: String = "chris/rv") -> EdgeVerdict {
        let body = GitReceivePackRequestTests.body(lines)
        let request = GitHubEdgeRequest.classify(host: "github.com", method: "POST", path: "/\(repo).git/git-receive-pack", body: body)!
        return GitHubEdgeRules.verdict(request, scope: scope)
    }

    static func rest(_ method: String, _ path: String, _ body: String = "") -> EdgeVerdict {
        let request = GitHubEdgeRequest.classify(host: "api.github.com", method: method, path: path, body: Array(body.utf8))!
        return GitHubEdgeRules.verdict(request, scope: scope)
    }

    static func graphQL(_ query: String, variables: String? = nil) -> EdgeVerdict {
        let body = GraphQLOperationReaderTests.body(query, variables: variables)
        let request = GitHubEdgeRequest.classify(host: "api.github.com", method: "POST", path: "/graphql", body: body)!
        return GitHubEdgeRules.verdict(request, scope: scope)
    }

    static func isPass(_ verdict: EdgeVerdict) -> Bool {
        if case .pass = verdict { return true }
        return false
    }

    // MARK: verdicts

    @Test func strictestWins() {
        let ask = EdgeVerdict.ask(EdgeAsk(summary: "x", binding: .exactRequest))
        #expect(EdgeVerdict.strictest([.pass(log: "a"), ask, .stop(reason: "s")]) == .stop(reason: "s"))
        #expect(EdgeVerdict.strictest([.pass(log: "a"), ask]) == ask)
        #expect(EdgeVerdict.strictest([.pass(log: "a"), .pass(log: "b")]) == .pass(log: "a; b"))
    }

    // MARK: git push

    @Test func featureBranchPushPasses() {
        #expect(Self.isPass(Self.push(["\(Self.a) \(Self.b) refs/heads/feature"])))
        #expect(Self.isPass(Self.push(["\(Self.a) \(Self.zero) refs/heads/old-feature"])))
    }

    @Test func pushToMainAsksAndBindsTheTuple() throws {
        let verdict = Self.push(["\(Self.a) \(Self.b) refs/heads/main"])
        let ask = try #require(verdict.ask)
        #expect(ask.summary.contains("push to main in chris/rv (aaaaaaaaaaaa..bbbbbbbbbbbb)"))
        #expect(ask.summary.contains("can't tell from the push whether it rewrites history"))
        #expect(ask.binding == .refUpdates([
            EdgeRefTuple(repository: "chris/rv", ref: "refs/heads/main", old: GitObjectName(Self.a)!, new: GitObjectName(Self.b)!),
        ]))
    }

    @Test func theRemotesDefaultBranchIsProtectedToo() {
        #expect(Self.push(["\(Self.a) \(Self.b) refs/heads/trunk"]).ask != nil)
        #expect(Self.push(["\(Self.a) \(Self.b) refs/heads/master"]).ask != nil)
    }

    @Test func deletingMainStops() {
        #expect(Self.push(["\(Self.a) \(Self.zero) refs/heads/main"]).isStop)
        // Even alongside a harmless update.
        #expect(Self.push(["\(Self.a) \(Self.b) refs/heads/f", "\(Self.a) \(Self.zero) refs/heads/main"]).isStop)
    }

    @Test func aForcePushToMainStopsWhenAncestryIsKnown() {
        let body = GitReceivePackRequestTests.body(["\(Self.a) \(Self.b) refs/heads/main"])
        let request = GitHubEdgeRequest.classify(host: "github.com", method: "POST", path: "/chris/rv/git-receive-pack", body: body)!
        #expect(GitHubEdgeRules.verdict(request, scope: Self.scope, fastForward: { _ in false }).isStop)
        let ask = GitHubEdgeRules.verdict(request, scope: Self.scope, fastForward: { _ in true }).ask
        #expect(ask?.summary.contains("rewrites") == false)
    }

    @Test func releaseLookingTagsAsk() {
        #expect(Self.push(["\(Self.zero) \(Self.b) refs/tags/v1.2.0"]).ask?.summary.contains("tag v1.2.0") == true)
        #expect(Self.push(["\(Self.a) \(Self.zero) refs/tags/v1.2.0"]).ask?.summary.contains("deletes tag") == true)
        #expect(Self.push(["\(Self.zero) \(Self.b) refs/tags/release-2026.12"]).ask != nil)
        #expect(Self.push(["\(Self.zero) \(Self.b) refs/tags/Release/3"]).ask != nil)
        #expect(Self.push(["\(Self.zero) \(Self.b) refs/tags/V2"]).ask != nil)
    }

    /// Settled decision: only release-looking tags ask; other tags pass and are logged.
    @Test func otherTagsPassAndAreLogged() {
        let created = Self.push(["\(Self.zero) \(Self.b) refs/tags/wip-snapshot"])
        #expect(Self.isPass(created))
        if case .pass(let log) = created { #expect(log.contains("refs/tags/wip-snapshot")) }
        #expect(Self.isPass(Self.push(["\(Self.a) \(Self.zero) refs/tags/build-17"])))
        // A tag to another repo still asks: that repo is foreign.
        #expect(Self.push(["\(Self.zero) \(Self.b) refs/tags/wip"], repo: "someone/else").ask != nil)
        // The API reads tags the same way.
        #expect(Self.isPass(Self.rest("POST", "/repos/chris/rv/git/refs", #"{"ref":"refs/tags/nightly","sha":"x"}"#)))
        #expect(Self.rest("DELETE", "/repos/chris/rv/git/refs/tags/v1").ask != nil)
        #expect(Self.isPass(Self.rest("DELETE", "/repos/chris/rv/git/refs/tags/nightly")))
    }

    /// Settled decision: a force-push to main can't be seen in the push body,
    /// so without an ancestry answer it stays an ask that says so.
    @Test func aForcePushToMainThatTheBodyCannotShowStillAsks() throws {
        let ask = try #require(Self.push(["\(Self.a) \(Self.b) refs/heads/main"]).ask)
        #expect(ask.summary.contains("can't tell from the push whether it rewrites history"))
    }

    @Test func pushToAnotherRepoAsks() {
        #expect(Self.push(["\(Self.a) \(Self.b) refs/heads/feature"], repo: "someone/else").ask != nil)
    }

    @Test func severalAsksBecomeOneBindingAllTuples() throws {
        let ask = try #require(Self.push(["\(Self.a) \(Self.b) refs/heads/main", "\(Self.zero) \(Self.b) refs/tags/v2"]).ask)
        guard case .refUpdates(let tuples) = ask.binding else {
            Issue.record("expected tuples")
            return
        }
        #expect(tuples.map(\.ref) == ["refs/heads/main", "refs/tags/v2"])
        #expect(ask.binding.canonical?.hasPrefix("rv.edge.ref-updates.v1\nchris/rv refs/heads/main") == true)
    }

    @Test func theBindingIgnoresRefOrderAndPackBytes() {
        let first = EdgeApprovalBinding.refUpdates([
            EdgeRefTuple(repository: "Chris/RV", ref: "refs/tags/v2", old: GitObjectName(Self.zero)!, new: GitObjectName(Self.b)!),
            EdgeRefTuple(repository: "chris/rv", ref: "refs/heads/main", old: GitObjectName(Self.a)!, new: GitObjectName(Self.b)!),
        ])
        let second = EdgeApprovalBinding.refUpdates([
            EdgeRefTuple(repository: "chris/rv", ref: "refs/heads/main", old: GitObjectName(Self.a)!, new: GitObjectName(Self.b)!),
            EdgeRefTuple(repository: "chris/rv", ref: "refs/tags/v2", old: GitObjectName(Self.zero)!, new: GitObjectName(Self.b)!),
        ])
        #expect(first.canonical == second.canonical)
        // A different new commit is a different approval.
        let third = EdgeApprovalBinding.refUpdates([
            EdgeRefTuple(repository: "chris/rv", ref: "refs/heads/main", old: GitObjectName(Self.a)!, new: GitObjectName(Self.a)!),
        ])
        #expect(third.canonical != second.canonical)
    }

    @Test func anUnreadablePushStops() {
        let request = GitHubEdgeRequest.classify(host: "github.com", method: "POST", path: "/chris/rv/git-receive-pack", body: Array("garbage".utf8))!
        #expect(GitHubEdgeRules.verdict(request, scope: Self.scope).isStop)
    }

    @Test func fetchesPass() {
        let request = GitHubEdgeRequest.classify(host: "github.com", method: "POST", path: "/chris/rv.git/git-upload-pack", body: [UInt8]())!
        #expect(Self.isPass(GitHubEdgeRules.verdict(request, scope: Self.scope)))
        #expect(GitHubEdgeRequest.classify(host: "example.com", method: "GET", path: "/", body: [UInt8]()) == nil)
    }

    // MARK: REST

    @Test func apiMergesAsk() {
        #expect(Self.rest("PUT", "/repos/chris/rv/pulls/12/merge").ask?.summary.contains("#12") == true)
        #expect(Self.rest("POST", "/repos/chris/rv/merges", #"{"base":"main","head":"f"}"#).ask != nil)
        #expect(Self.isPass(Self.rest("POST", "/repos/chris/rv/merges", #"{"base":"feature","head":"f"}"#)))
    }

    @Test func workflowFilesAsk() {
        #expect(Self.rest("PUT", "/repos/chris/rv/contents/.github/workflows/ci.yml", #"{"branch":"feature"}"#).ask != nil)
        #expect(Self.isPass(Self.rest("PUT", "/repos/chris/rv/contents/README.md", #"{"branch":"feature"}"#)))
        // No branch means the default branch.
        #expect(Self.rest("PUT", "/repos/chris/rv/contents/README.md", #"{"message":"m"}"#).ask != nil)
    }

    @Test func refWritesThroughTheAPI() {
        #expect(Self.rest("DELETE", "/repos/chris/rv/git/refs/heads/main").isStop)
        #expect(Self.rest("PATCH", "/repos/chris/rv/git/refs/heads/main", #"{"sha":"x","force":true}"#).isStop)
        #expect(Self.rest("PATCH", "/repos/chris/rv/git/refs/heads/main", #"{"sha":"x"}"#).ask != nil)
        #expect(Self.rest("POST", "/repos/chris/rv/git/refs", #"{"ref":"refs/tags/v1","sha":"x"}"#).ask != nil)
        #expect(Self.isPass(Self.rest("POST", "/repos/chris/rv/git/refs", #"{"ref":"refs/heads/f","sha":"x"}"#)))
        #expect(Self.isPass(Self.rest("DELETE", "/repos/chris/rv/git/refs/heads/f")))
    }

    @Test func repoLevelChanges() {
        #expect(Self.rest("DELETE", "/repos/chris/rv").isStop)
        #expect(Self.rest("PATCH", "/repos/chris/rv", #"{"private":false}"#).ask != nil)
        #expect(Self.rest("POST", "/repos/chris/rv/releases", #"{"tag_name":"v1"}"#).ask != nil)
        #expect(Self.rest("POST", "/repos/chris/rv/actions/workflows/ci.yml/dispatches").ask != nil)
        #expect(Self.rest("PUT", "/repos/chris/rv/actions/secrets/X").ask != nil)
        #expect(Self.rest("PUT", "/repos/chris/rv/branches/main/protection").ask != nil)
    }

    @Test func everydayWritesPass() {
        #expect(Self.isPass(Self.rest("POST", "/repos/chris/rv/pulls", #"{"title":"t","head":"f","base":"main"}"#)))
        #expect(Self.isPass(Self.rest("POST", "/repos/chris/rv/issues/3/comments", #"{"body":"hi"}"#)))
        #expect(Self.isPass(Self.rest("GET", "/repos/someone/else/contents/x")))
    }

    @Test func writesToAnotherRepoAsk() {
        #expect(Self.rest("POST", "/repos/someone/else/issues", #"{"title":"t"}"#).ask?.summary.contains("not this project's remote") == true)
    }

    @Test func releaseAssetUploadsAsk() {
        let request = GitHubEdgeRequest.classify(host: "uploads.github.com", method: "POST", path: "/repos/chris/rv/releases/1/assets", body: [UInt8]())!
        #expect(GitHubEdgeRules.verdict(request, scope: Self.scope).ask != nil)
    }

    // MARK: GraphQL

    @Test func graphQLMergesAsk() {
        #expect(Self.graphQL("mutation { mergePullRequest(input: {pullRequestId: \"1\"}) { clientMutationId } }").ask != nil)
        #expect(Self.graphQL("mutation { enablePullRequestAutoMerge(input: {pullRequestId: \"1\"}) { clientMutationId } }").ask != nil)
    }

    /// Settled decision: GraphQL deleteRef names its ref only by node id, so it asks.
    @Test func graphQLDeleteRefAsks() {
        let query = "mutation($input: DeleteRefInput!) { deleteRef(input: $input) { clientMutationId } }"
        let ask = Self.graphQL(query, variables: #"{"input":{"refId":"REF_kwDO"}}"#).ask
        #expect(ask?.summary.contains("ref deletion") == true)
    }

    @Test func graphQLQueriesAndEverydayMutationsPass() {
        #expect(Self.isPass(Self.graphQL("query { viewer { login } }")))
        #expect(Self.isPass(Self.graphQL("mutation { createPullRequest(input: {}) { pullRequest { url } } addComment(input: {}) { clientMutationId } }")))
    }

    @Test func graphQLCreateRefReadsItsInput() {
        let query = "mutation($input: CreateRefInput!) { createRef(input: $input) { ref { id } } }"
        #expect(Self.graphQL(query, variables: #"{"input":{"name":"refs/tags/v1","oid":"x","repositoryId":"R"}}"#).ask != nil)
        #expect(Self.isPass(Self.graphQL(query, variables: #"{"input":{"name":"refs/heads/f","oid":"x","repositoryId":"R"}}"#)))
        // Inline literal input: not read, so it asks.
        #expect(Self.graphQL("mutation { createRef(input: {name: \"refs/heads/f\"}) { ref { id } } }").ask != nil)
    }

    @Test func graphQLCommitOnBranch() {
        let query = "mutation($input: CreateCommitOnBranchInput!) { createCommitOnBranch(input: $input) { commit { url } } }"
        func vars(_ branch: String, _ path: String) -> String {
            #"{"input":{"branch":{"branchName":"\#(branch)","repositoryNameWithOwner":"chris/rv"},"fileChanges":{"additions":[{"path":"\#(path)","contents":""}]}}}"#
        }
        #expect(Self.isPass(Self.graphQL(query, variables: vars("feature", "src/a.swift"))))
        #expect(Self.graphQL(query, variables: vars("main", "src/a.swift")).ask != nil)
        #expect(Self.graphQL(query, variables: vars("feature", ".github/workflows/x.yml")).ask != nil)
        // Another repo, or one the call does not name plainly, asks.
        let mine = vars("feature", "src/a.swift")
        #expect(Self.isPass(Self.graphQL(query, variables: mine.replacingOccurrences(of: "chris/rv", with: "Chris/RV"))))
        for other in [
            mine.replacingOccurrences(of: "chris/rv", with: "someone/other"),
            mine.replacingOccurrences(of: "chris/rv", with: "chris/rv/x"),
            mine.replacingOccurrences(of: #","repositoryNameWithOwner":"chris/rv""#, with: ""),
            mine.replacingOccurrences(of: #""branchName""#, with: #""id":"REF_x","branchName""#),
        ] {
            #expect(Self.graphQL(query, variables: other).ask != nil, "\(other)")
        }
    }

    @Test func unreadableGraphQLAsks() {
        let request = GitHubEdgeRequest.classify(host: "api.github.com", method: "POST", path: "/graphql", body: Array("{".utf8))!
        #expect(GitHubEdgeRules.verdict(request, scope: Self.scope).ask?.binding == .exactRequest)
    }

    // MARK: remotes

    @Test(arguments: [
        ("https://github.com/Chris/rv.git", "chris/rv"),
        ("git@github.com:chris/rv.git", "chris/rv"),
        ("ssh://git@github.com/chris/rv", "chris/rv"),
        ("https://token@github.com/chris/rv/", "chris/rv"),
        ("ssh://git@github.com:22/chris/rv.git", "chris/rv"),
        ("https://me:token@github.com:443/chris/rv", "chris/rv"),
        // Not a port: the owner `22`.
        ("git@github.com:22/rv.git", "22/rv"),
    ])
    func readsRemotes(url: String, expected: String) {
        #expect(GitHubRepository(remoteURL: url)?.description == expected)
    }

    @Test func otherHostsAreNotGitHubRemotes() {
        #expect(GitHubRepository(remoteURL: "https://gitlab.com/chris/rv.git") == nil)
        #expect(GitHubRepository(remoteURL: "https://github.com/chris") == nil)
        #expect(GitHubRepository(remoteURL: "https://github.com:8443/chris/rv") == nil)
    }
}
