import Foundation

/// `owner/name` of a GitHub repository, compared case-insensitively.
public struct GitHubRepository: Hashable, Sendable, CustomStringConvertible {
    public let owner: String
    public let name: String

    public init?(owner: some StringProtocol, name: some StringProtocol) {
        var name = String(name)
        if name.hasSuffix(".git") { name.removeLast(4) }
        guard Self.isPart(owner), Self.isPart(name) else { return nil }
        self.owner = owner.lowercased()
        self.name = name.lowercased()
    }

    /// From a remote URL: `https://github.com/o/r(.git)`, `ssh://git@github.com/o/r`
    /// or `git@github.com:o/r.git`, with the scheme's own port or none.
    /// Nil for any other host.
    public init?(remoteURL: String) {
        var rest = Substring(remoteURL)
        var port = ""
        for (prefix, usual) in [("https://", ":443/"), ("http://", ":80/"), ("ssh://", ":22/"), ("git://", ":9418/")]
        where rest.hasPrefix(prefix) {
            rest = rest.dropFirst(prefix.count)
            port = usual
            break
        }
        if let at = rest.firstIndex(of: "@"), rest[..<at].contains("/") == false { rest = rest[rest.index(after: at)...] }
        guard let separator = rest.firstIndex(where: { $0 == "/" || $0 == ":" }),
            rest[..<separator].lowercased() == "github.com"
        else { return nil }
        // Only a URL has a port: in `git@github.com:22/r` it is the owner.
        let hasPort = port.isEmpty == false && rest[separator...].hasPrefix(port)
        let path = hasPort ? rest[separator...].dropFirst(port.count) : rest[rest.index(after: separator)...]
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        let trimmed = parts.last == "" ? Array(parts.dropLast()) : parts
        guard trimmed.count == 2 else { return nil }
        self.init(owner: trimmed[0], name: trimmed[1])
    }

    public var description: String { "\(owner)/\(name)" }

    static func isPart(_ text: some StringProtocol) -> Bool {
        (1...100).contains(text.utf8.count) && text != "." && text != ".."
            && text.utf8.allSatisfy {
                ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                    || $0 == UInt8(ascii: "-") || $0 == UInt8(ascii: "_") || $0 == UInt8(ascii: ".")
            }
    }
}

/// What the GitHub rules know about the project (plan piece 4.2).
public struct GitHubEdgeScope: Hashable, Sendable {
    /// The project's own remote. Writes to any other repo ask. Nil when
    /// rv could not read it: then every repo counts as foreign, so every
    /// write asks (fail closed).
    public var repository: GitHubRepository?
    /// Branch names treated as the default branch. `main` and `master`
    /// always; add the remote's real default when rv knows it.
    public var protectedBranches: Set<String>

    public init(repository: GitHubRepository?, defaultBranch: String? = nil) {
        self.repository = repository
        self.protectedBranches = Set(["main", "master"] + (defaultBranch.map { [$0] } ?? []))
    }

    func isProtected(_ branch: String) -> Bool { protectedBranches.contains(branch) }

    func isForeign(_ repository: GitHubRepository) -> Bool {
        self.repository.map { $0 != repository } ?? true
    }
}

/// One request toward GitHub, as the rules read it.
public enum GitHubEdgeRequest: Equatable, Sendable {
    /// `POST /o/r.git/git-receive-pack` on github.com: a push.
    case push(GitHubRepository, Result<GitReceivePackRequest, GitReceivePackRequest.Failure>)
    /// `api.github.com` REST, or any write to `uploads.github.com`.
    case rest(host: String, method: String, path: String, body: [UInt8])
    /// `POST api.github.com/graphql`.
    case graphQL(Result<GraphQLRequestSummary, GraphQLRequestSummary.Failure>)
    /// Anything else on a GitHub host: fetch, clone, reads.
    case other(method: String, path: String)

    /// Nil when `host` is not a GitHub host. `path` has no query string.
    public static func classify(host: String, method: String, path: String, body: some Collection<UInt8>)
        -> GitHubEdgeRequest?
    {
        let host = host.lowercased()
        let method = method.uppercased()
        switch host {
        case "github.com", "www.github.com":
            let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst()
            if method == "POST", segments.count == 3, segments.last == "git-receive-pack",
                let repository = GitHubRepository(owner: segments[segments.startIndex], name: segments[segments.startIndex + 1])
            {
                return .push(repository, GitReceivePackRequest.parse(body))
            }
            return .other(method: method, path: path)
        case "api.github.com":
            if path == "/graphql" || path == "/graphql/" {
                return method == "POST" ? .graphQL(GraphQLRequestSummary.parse(body: body)) : .other(method: method, path: path)
            }
            return .rest(host: host, method: method, path: path, body: Array(body))
        case "uploads.github.com":
            return .rest(host: host, method: method, path: path, body: Array(body))
        default:
            return nil
        }
    }
}

/// The one GitHub rule table for git, REST and GraphQL (plan piece 4.2).
///
/// - Ask: a push to the default branch (or `main`/`master`), a push of
///   a release-looking tag (`v*`, `release*`; other tags pass and are
///   logged), a merge through the API, a write to a workflow file where the
///   request shows the path, a release, repo settings, starting a workflow,
///   and any write to a repo other than the project's remote.
/// - Stop: deleting the default branch, a force update of it where the
///   request says so (REST `force: true`, or an ancestry check that found
///   the push is not a fast-forward), and deleting the repo.
/// - Pass and log: everything else, such as a push to a feature branch,
///   opening a pull request, comments and reads.
///
/// What a request cannot show is said in the ask: a git push carries no
/// file list (workflow edits by push are not seen; a token without the
/// `workflow` scope makes GitHub refuse them) and no force flag (an update
/// of the default branch asks whether or not it rewrites history, unless
/// the caller's ancestry check answers). Settled: a force-push to the
/// default branch that the body cannot show stays an ask, never a guess
/// at stop; the ask says rv can't tell.
///
/// GraphQL `deleteRef` names the ref only by node id, so it always asks.
public enum GitHubEdgeRules {
    /// `fastForward` answers whether `new` descends from `old` for an
    /// update, when the caller can look (nil: unknown).
    public static func verdict(
        _ request: GitHubEdgeRequest, scope: GitHubEdgeScope,
        fastForward: (GitRefUpdate) -> Bool? = { _ in nil }
    ) -> EdgeVerdict {
        switch request {
        case .push(let repository, .success(let push)):
            return pushVerdict(push, repository: repository, scope: scope, fastForward: fastForward)
        case .push(let repository, .failure(let failure)):
            return .stop(reason: "rv could not read this push to \(repository) (\(failure)), so it can't say what it changes")
        case .graphQL(.success(let summary)):
            return graphQLVerdict(summary, scope: scope)
        case .graphQL(.failure(let failure)):
            return .ask(EdgeAsk(
                summary: "a GitHub GraphQL call rv could not read (\(failure))", binding: .exactRequest))
        case .rest(let host, let method, let path, let body):
            return restVerdict(host: host, method: method, path: path, body: body, scope: scope)
        case .other(let method, let path):
            return .pass(log: "\(method) \(path)")
        }
    }

    // MARK: git push

    static func pushVerdict(
        _ push: GitReceivePackRequest, repository: GitHubRepository, scope: GitHubEdgeScope,
        fastForward: (GitRefUpdate) -> Bool?
    ) -> EdgeVerdict {
        let foreign = scope.isForeign(repository)
        let verdicts = push.updates.map { update -> EdgeVerdict in
            let tuple = EdgeRefTuple(repository: repository.description, ref: update.ref, old: update.old, new: update.new)
            let range = "\(update.old.short)..\(update.new.short)"
            func ask(_ summary: String, note: String? = nil) -> EdgeVerdict {
                let text = summary + " in \(repository) (\(range))" + (note.map { "; \($0)" } ?? "")
                return .ask(EdgeAsk(summary: text, binding: .refUpdates([tuple])))
            }
            if let branch = update.branch, scope.isProtected(branch) {
                switch update.kind {
                case .delete:
                    return .stop(reason: "the push deletes \(branch) in \(repository)")
                case .create:
                    return ask("push that creates \(branch)")
                case .update:
                    switch fastForward(update) {
                    case false?: return .stop(reason: "the push rewrites \(branch) in \(repository) (force-push)")
                    case true?: return ask("push to \(branch)")
                    case nil: return ask("push to \(branch)", note: "rv can't tell from the push whether it rewrites history")
                    }
                }
            }
            if let tag = update.tag, isReleaseTag(tag) {
                return ask(update.kind == .delete ? "push that deletes tag \(tag)" : "push of tag \(tag)")
            }
            if foreign { return ask("push of \(update.ref) to a repo that is not this project's remote") }
            return .pass(log: "push \(update.kind.rawValue) \(update.ref) in \(repository) \(range)")
        }
        guard push.signed else { return EdgeVerdict.strictest(verdicts) }
        // A push certificate is read the way git reads it, but rv does not
        // check the signature or vouch for it: a signed push always asks.
        let tuples = push.updates.map {
            EdgeRefTuple(repository: repository.description, ref: $0.ref, old: $0.old, new: $0.new)
        }
        let signed = EdgeVerdict.ask(EdgeAsk(
            summary: "signed push (push certificate) to \(repository): \(push.updates.map(\.ref).joined(separator: ", "))",
            binding: .refUpdates(tuples)))
        return EdgeVerdict.strictest(verdicts + [signed])
    }

    // MARK: REST

    static func restVerdict(host: String, method: String, path: String, body: [UInt8], scope: GitHubEdgeScope)
        -> EdgeVerdict
    {
        let line = "\(method) \(host)\(path)"
        if ["GET", "HEAD", "OPTIONS"].contains(method) { return .pass(log: line) }
        func ask(_ summary: String) -> EdgeVerdict { .ask(EdgeAsk(summary: summary, binding: .exactRequest)) }
        if host == "uploads.github.com" { return ask("upload of a release asset (\(path))") }
        let segments = path.split(separator: "/", omittingEmptySubsequences: false).dropFirst().map(String.init)
        // `/repositories/{id}/...` serves the same writes by numeric id; rv
        // can't tell which repo or route that is, so every write there asks.
        if segments.first?.lowercased() == "repositories" {
            return ask("\(method) to a repository by id (\(path)); rv can't tell which repo or what it changes")
        }
        guard segments.count >= 3, segments[0] == "repos",
            let repository = GitHubRepository(owner: segments[1], name: segments[2])
        else { return .pass(log: line) }
        let rest = Array(segments.dropFirst(3))
        let json = (try? JSONDecoder().decode(JSONValue.self, from: Data(body)))
        let verdict = repoVerdict(method: method, rest: rest, json: json, repository: repository, scope: scope)
        if case .pass = verdict, scope.isForeign(repository) {
            return ask("\(method) to \(repository), which is not this project's remote (\(path))")
        }
        return verdict
    }

    static func repoVerdict(
        method: String, rest: [String], json: JSONValue?, repository: GitHubRepository, scope: GitHubEdgeScope
    ) -> EdgeVerdict {
        func ask(_ summary: String) -> EdgeVerdict {
            .ask(EdgeAsk(summary: summary + " in \(repository)", binding: .exactRequest))
        }
        let line = "\(method) /repos/\(repository)/\(rest.joined(separator: "/"))"
        let pass = EdgeVerdict.pass(log: line)
        switch (method, rest.first) {
        case ("DELETE", nil):
            return .stop(reason: "deleting the repository \(repository)")
        case ("PATCH", nil):
            return ask("change to repository settings")
        case (_, "pulls") where rest.count == 3 && rest[2] == "merge" && method == "PUT":
            return ask("merge of pull request #\(rest[1]) through the API")
        case ("POST", "merges"):
            let base = json?["base"]?.string
            return base.map(scope.isProtected) == false ? pass : ask("merge into \(base ?? "the default branch") through the API")
        case (_, "contents") where ["PUT", "DELETE"].contains(method):
            let file = rest.dropFirst().joined(separator: "/")
            if Self.isWorkflowPath(file) { return ask("change to workflow file \(file) through the API") }
            let branch = json?["branch"]?.string
            // No branch means the default branch.
            return branch.map(scope.isProtected) == false
                ? pass : ask("change to \(file) on \(branch ?? "the default branch") through the API")
        case ("POST", "git") where rest.count == 2 && rest[1] == "refs":
            guard let ref = json?["ref"]?.string else { return ask("ref creation rv could not read") }
            return refVerdict(ref: ref, deleting: false, force: false, scope: scope, ask: ask) ?? pass
        case ("PATCH", "git"), ("DELETE", "git"):
            guard rest.count >= 4, rest[1] == "refs" else { return pass }
            let ref = "refs/" + rest.dropFirst(2).joined(separator: "/")
            let force = json?["force"]?.bool == true
            return refVerdict(ref: ref, deleting: method == "DELETE", force: force, scope: scope, ask: ask) ?? pass
        case (_, "releases"):
            return ask("release change (\(method) \(rest.joined(separator: "/")))")
        case ("POST", "dispatches"):
            return ask("repository_dispatch, which starts workflows")
        case (_, "actions"):
            if rest.contains("dispatches") || rest.contains(where: { $0.hasPrefix("rerun") }) {
                return ask("start of a workflow run")
            }
            if rest.contains("secrets") || rest.contains("variables") || rest.contains("permissions") {
                return ask("change to Actions settings or secrets")
            }
            return pass
        case (_, "branches") where rest.contains("protection"):
            return ask("change to branch protection")
        case (_, "rulesets"), (_, "hooks"), (_, "keys"), (_, "collaborators"), (_, "environments"), (_, "transfer"):
            return ask("change to repository access or settings (\(rest[0]))")
        default:
            return pass
        }
    }

    /// Ask or stop for a ref write through the API; nil to pass.
    static func refVerdict(
        ref: String, deleting: Bool, force: Bool, scope: GitHubEdgeScope, ask: (String) -> EdgeVerdict
    ) -> EdgeVerdict? {
        if ref.hasPrefix("refs/heads/") {
            let branch = String(ref.dropFirst("refs/heads/".count))
            guard scope.isProtected(branch) else { return nil }
            if deleting { return .stop(reason: "deleting \(branch) through the API") }
            if force { return .stop(reason: "force update of \(branch) through the API") }
            return ask("update of \(branch) through the API")
        }
        if ref.hasPrefix("refs/tags/") {
            let tag = String(ref.dropFirst("refs/tags/".count))
            guard isReleaseTag(tag) else { return nil }
            return ask(deleting ? "deletion of tag \(tag) through the API" : "tag \(tag) through the API")
        }
        return nil
    }

    /// A tag that looks like a release (settled: `v*` and `release*`, any
    /// case). Those ask; other tags pass and are logged.
    public static func isReleaseTag(_ tag: String) -> Bool {
        let lowered = tag.lowercased()
        return lowered.hasPrefix("v") || lowered.hasPrefix("release")
    }

    static func isWorkflowPath(_ path: String) -> Bool {
        let lowered = path.lowercased()
        return lowered.hasPrefix(".github/workflows/") || lowered.hasPrefix(".github/actions/")
    }

    // MARK: GraphQL

    /// Mutations that always ask, and what the user reads.
    static let askingMutations: [String: String] = [
        "mergePullRequest": "merge of a pull request through the API",
        "enablePullRequestAutoMerge": "auto-merge turned on for a pull request",
        "enqueuePullRequest": "pull request added to the merge queue",
        "mergeBranch": "branch merge through the API",
        "updateRef": "ref update through the API (rv can't tell which branch, or whether it is forced)",
        "updateRefs": "ref updates through the API (rv can't tell which branches, or whether they are forced)",
        "deleteRef": "ref deletion through the API (rv can't tell which ref from the call)",
        "updateRepository": "change to repository settings",
        "archiveRepository": "repository archived",
        "unarchiveRepository": "repository unarchived",
        "createBranchProtectionRule": "change to branch protection",
        "updateBranchProtectionRule": "change to branch protection",
        "deleteBranchProtectionRule": "change to branch protection",
        "createRepositoryRuleset": "change to repository rules",
        "updateRepositoryRuleset": "change to repository rules",
        "deleteRepositoryRuleset": "change to repository rules",
        "updateEnvironment": "change to a deployment environment",
        "deleteEnvironment": "change to a deployment environment",
    ]

    static func graphQLVerdict(_ summary: GraphQLRequestSummary, scope: GitHubEdgeScope) -> EdgeVerdict {
        let mutations = summary.operations.filter { $0.type == .mutation }
        guard mutations.isEmpty == false else {
            return .pass(log: "graphql query \(summary.operations.compactMap(\.name).joined(separator: ","))")
        }
        var verdicts: [EdgeVerdict] = []
        func ask(_ text: String) { verdicts.append(.ask(EdgeAsk(summary: text, binding: .exactRequest))) }
        if mutations.contains(where: \.unresolvedSpread) { ask("a GraphQL mutation that spreads a fragment rv can't see") }
        for operation in mutations {
            for field in operation.fields {
                graphQLFieldVerdict(field, input: Self.input(of: field, in: operation), scope: scope, into: &verdicts)
            }
        }
        return EdgeVerdict.strictest(verdicts)
    }

    /// The `input` argument's value, only when the call is exactly
    /// `field(input: $name)` and the same batch item sends `name`. An inline
    /// literal, another argument, or a missing variable gives nil (ask).
    static func input(of field: GraphQLRequestSummary.RootField, in operation: GraphQLRequestSummary.Operation) -> JSONValue? {
        guard field.arguments.count == 1, case .variable(let name)? = field.arguments["input"],
            let value = operation.variables?[name], value.isNull == false
        else { return nil }
        return value
    }

    static func graphQLFieldVerdict(
        _ root: GraphQLRequestSummary.RootField, input: JSONValue?, scope: GitHubEdgeScope, into verdicts: inout [EdgeVerdict]
    ) {
        func ask(_ text: String) { verdicts.append(.ask(EdgeAsk(summary: text, binding: .exactRequest))) }
        let field = root.name
        if let text = askingMutations[field] {
            ask(text)
            return
        }
        switch field {
        case "createRef":
            // `name` is the full ref, such as `refs/tags/v1.0.0`.
            guard let ref = input?["name"]?.string else {
                ask("ref creation through the API rv could not read")
                return
            }
            if let verdict = refVerdict(ref: ref, deleting: false, force: false, scope: scope, ask: {
                .ask(EdgeAsk(summary: $0, binding: .exactRequest))
            }) {
                verdicts.append(verdict)
            } else {
                verdicts.append(.pass(log: "graphql createRef \(ref)"))
            }
        case "createCommitOnBranch":
            guard let branch = input?["branch"]?["branchName"]?.string else {
                ask("commit through the API to a branch rv could not read")
                return
            }
            let paths = (input?["fileChanges"]?["additions"]?.arrayValues ?? [])
                + (input?["fileChanges"]?["deletions"]?.arrayValues ?? [])
            let workflow = paths.compactMap { $0["path"]?.string }.first(where: isWorkflowPath)
            let short = branch.hasPrefix("refs/heads/") ? String(branch.dropFirst(11)) : branch
            if let workflow {
                ask("change to workflow file \(workflow) through the API")
            } else if scope.isProtected(short) {
                ask("commit to \(short) through the API")
            } else if input?["branch"]?["id"].map(\.isNull) == false {
                ask("commit through the API to a branch named by id; rv can't tell which repo that is")
            } else if let repository = Self.repository(of: input?["branch"]) {
                if scope.isForeign(repository) {
                    ask("commit to \(short) in \(repository), which is not this project's remote")
                } else {
                    verdicts.append(.pass(log: "graphql createCommitOnBranch \(short)"))
                }
            } else {
                ask("commit to \(short) through the API in a repo rv could not read")
            }
        default:
            verdicts.append(.pass(log: "graphql \(field)"))
        }
    }

    /// The `repositoryNameWithOwner` (`owner/name`) of a commit's branch.
    static func repository(of branch: JSONValue?) -> GitHubRepository? {
        let parts = branch?["repositoryNameWithOwner"]?.string?.split(separator: "/", omittingEmptySubsequences: false) ?? []
        return parts.count == 2 ? GitHubRepository(owner: parts[0], name: parts[1]) : nil
    }
}

extension JSONValue {
    /// Array elements, or nil for any other case.
    var arrayValues: [JSONValue]? {
        guard case .array(let values) = self else { return nil }
        return values
    }
}
