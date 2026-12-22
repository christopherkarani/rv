import Foundation
import RVDomain

/// Which rule table reads a gateway entry's requests (plan pieces 4.1,
/// 4.2, 5.1, 5.2). Off (nil) unless the launch turns it on with
/// `SecretGateway.guardEdge`, so `rv run` outside a box keeps today's rules.
enum GatewayEdgeTable: Sendable, Equatable {
    case github(GitHubEdgeScope)
    case publish
    case aws(service: String)

    /// The table for an entry bound to `upstream`, or nil when none applies.
    static func forUpstream(_ upstream: URL, signing: AWSSigningBinding?, scope: GitHubEdgeScope) -> GatewayEdgeTable? {
        if let signing { return .aws(service: signing.service) }
        let host = upstream.host?.lowercased() ?? ""
        if ["github.com", "www.github.com", "api.github.com", "uploads.github.com"].contains(host) { return .github(scope) }
        if PublishRegistry.of(host: host) != nil { return .publish }
        return nil
    }
}

extension SecretGateway {
    /// What happened to a request the edge read.
    enum EdgeOutcome {
        /// Forward it. `held` is true when a human was asked and said yes,
        /// so the caller re-checks the entry as it does after an `approve` hold.
        case proceed(held: Bool, log: String?)
        case refuse(GatewayRefusal)
        /// The gateway already answered (a git push gets git's own protocol).
        case answered
    }

    /// Turns on the edge rule table for each of `placeholders`, chosen by
    /// its upstream. Box launches call this; `scope` names the project's remote.
    func guardEdge(_ placeholders: [SecretPlaceholder], scope: GitHubEdgeScope) {
        lock.lock()
        for placeholder in placeholders {
            guard let entry = entries[placeholder.token] else { continue }
            entries[placeholder.token]?.edge = GatewayEdgeTable.forUpstream(
                entry.upstream, signing: entry.signingBinding, scope: scope)
        }
        lock.unlock()
    }

    /// The verdict of `entry`'s table on this request, or nil when it has none.
    /// Reads only what the agent sent: the pre-substitution path (redacted)
    /// and the body, which the gateway never substitutes.
    static func edgeVerdict(
        _ entry: Entry, method: String, route: GatewayRoute, basePath: String,
        headers: [(name: String, value: String)], body: Data
    ) -> (verdict: EdgeVerdict, push: GitReceivePackRequest?)? {
        guard let table = entry.edge else { return nil }
        let remainder = route.remainder
        let queryStart = remainder.firstIndex(of: "?") ?? remainder.endIndex
        let rawPath = SecretPlaceholder.redacted(basePath + remainder[..<queryStart])
        let query = String(remainder[queryStart...].dropFirst())
        let host = entry.upstream.host?.lowercased() ?? ""
        let encoding = headers.first { $0.name.lowercased() == "content-encoding" }?.value.lowercased()
        let encoded = encoding.map { $0 != "identity" && $0.isEmpty == false } ?? false
        switch table {
        case .github(let scope):
            guard let path = GatewayAccess.normalizedPath(rawPath.isEmpty ? "/" : rawPath) else {
                return (.ask(EdgeAsk(summary: "a GitHub call to a path rv can't read plainly", binding: .exactRequest)), nil)
            }
            guard let request = GitHubEdgeRequest.classify(host: host, method: method, path: path, body: body) else {
                return nil
            }
            if encoded, case .push(let repository, _) = request {
                return (.stop(reason: "rv can't read a \(encoding ?? "") encoded push to \(repository)"), nil)
            }
            if encoded, method != "GET", method != "HEAD" {
                return (.ask(EdgeAsk(summary: "a GitHub call with a body rv can't read (\(encoding ?? ""))", binding: .exactRequest)), nil)
            }
            var push: GitReceivePackRequest?
            if case .push(_, .success(let parsed)) = request { push = parsed }
            return (GitHubEdgeRules.verdict(request, scope: scope), push)
        case .publish:
            return PublishGuard.verdict(host: host, method: method, path: rawPath.isEmpty ? "/" : rawPath).map { ($0, nil) }
        case .aws(let service):
            let call = AWSEdgeCall(
                service: service, method: method, path: rawPath, query: query,
                target: headers.first { $0.name.lowercased() == "x-amz-target" }?.value,
                contentType: headers.first { $0.name.lowercased() == "content-type" }?.value,
                body: encoded ? [] : Array(body))
            return (AWSEdgeRules.verdict(call), nil)
        }
    }

    /// Applies the edge verdict: pass goes on, stop refuses, ask holds the
    /// request for a human, bound to exactly what the ask names, once.
    func edge(
        _ entry: Entry, token: String, client: Int32, method: String, route: GatewayRoute, basePath: String,
        url: URL, target: String, headers: [(name: String, value: String)], body: Data, started: DispatchTime
    ) -> EdgeOutcome {
        // A push rule (`github-push`, the box's git binding) is spent only
        // where the edge rules read the push: with no table, refuse it.
        if entry.edge == nil, entry.rules.contains(where: \.allowsGitPush),
            Self.isGitPush(method: method, remainder: route.remainder)
        {
            return .refuse(.outsideAllowRules)
        }
        // gh's box key (`RV_GH_GITHUB`) writes only where the edge rules read it.
        if BoxGitHubAPI.refusesUnguarded(secret: entry.secret, edge: entry.edge, method: method) {
            return .refuse(.outsideAllowRules)
        }
        guard let (verdict, push) = Self.edgeVerdict(
            entry, method: method, route: route, basePath: basePath, headers: headers, body: body)
        else { return .proceed(held: false, log: nil) }
        func refuse(_ refusal: GatewayRefusal, line: String) -> EdgeOutcome {
            guard let push else { return .refuse(refusal) }
            answerPush(client, push: push, refusal: refusal, line: line, entry: entry, method: method, route: route, started: started)
            return .answered
        }
        switch verdict {
        case .pass(let log):
            return .proceed(held: false, log: "edge pass: \(log)")
        case .stop(let reason):
            return refuse(.edgeStopped, line: "stopped: \(reason). No approval can allow this.")
        case .ask(let ask):
            switch edgeApproval(entry, token: token, ask: ask, method: method, url: url, route: route,
                basePath: basePath, target: target, headers: headers, body: body)
            {
            case nil: return .proceed(held: true, log: "edge ask approved: \(ask.summary)")
            case .approvalPending?:
                return refuse(.approvalPending, line: "waiting for your OK: \(ask.summary). Approve it in rv, then run the same command again.")
            case let refusal?:
                return refuse(refusal, line: "\(refusal.reason): \(ask.summary)")
            }
        }
    }

    /// A smart-HTTP push: the receive-pack POST, or the ref advertisement
    /// that starts one. Case-folded the way `approve` rules fold.
    static func isGitPush(method: String, remainder: String) -> Bool {
        let queryStart = remainder.firstIndex(of: "?") ?? remainder.endIndex
        var path = remainder[..<queryStart].lowercased()
        while path.hasSuffix("/") { path.removeLast() }
        if path.hasSuffix("/git-receive-pack") || path == "git-receive-pack" { return true }
        let query = GatewayAccess.queryPairs(String(remainder[queryStart...].dropFirst()))
        return query.contains { $0.name.lowercased() == "service" && $0.value.lowercased() == "git-receive-pack" }
    }

    /// Files (or finds) the approval for `ask` and waits for it, like an
    /// `approve` rule does. A ref-update ask binds the tuples, not the pack
    /// bytes, so the retried push matches. Nil means approved and consumed.
    func edgeApproval(
        _ entry: Entry, token: String, ask: EdgeAsk, method: String, url: URL, route: GatewayRoute, basePath: String,
        target: String, headers: [(name: String, value: String)], body: Data
    ) -> GatewayRefusal? {
        guard let approver = entry.approver, let subject = approver.subject(), subject.agent?.isUsable == true else {
            return .approvalUnavailable
        }
        let shown = SecretRequestAction.Header(name: "x-rv-edge", value: String(ask.summary.prefix(Self.shownHeaderBytes * 2)))
        let path = basePath + SecretPlaceholder.redactedPath(route.remainder)
        let action: SecretRequestAction
        if let canonical = ask.binding.canonical {
            // Bound to the tuples: no target query, body bytes or headers.
            let bound = RVDigest.sha256Hex(Array(canonical.utf8))
            action = SecretRequestAction(
                secret: entry.secret, method: method, host: url.host ?? "", path: path,
                targetSHA256: RVDigest.sha256Hex(Array(path.utf8)), bodySHA256: bound, bodyBytes: 0,
                headersSHA256: bound, operationHeaders: [shown])
        } else {
            let bound = Self.requestHeaders(headers)
            action = SecretRequestAction(
                secret: entry.secret, method: method, host: url.host ?? "", path: path,
                targetSHA256: RVDigest.sha256Hex(Array(target.utf8)), bodySHA256: RVDigest.sha256Hex(Array(body)),
                bodyBytes: body.count, headersSHA256: bound.sha256, operationHeaders: [shown] + bound.operation)
        }
        return fileApproval(action, token: token, approver: approver, subject: subject, policy: "edge: \(ask.summary)")
    }

    /// Writes git's own answer to a held or refused push, so `git push`
    /// prints `remote: rv: ...` and `! [remote rejected] … (… by rv …)` instead of "HTTP 403".
    private func answerPush(
        _ client: Int32, push: GitReceivePackRequest, refusal: GatewayRefusal, line: String, entry: Entry,
        method: String, route: GatewayRoute, started: DispatchTime
    ) {
        let reason: String
        switch refusal {
        case .approvalPending: reason = "waiting for your OK in rv; approve it there, then git push again"
        case .edgeStopped: reason = "stopped by rv; no approval can allow this"
        default: reason = "refused by rv: \(refusal.reason)"
        }
        let body = GitReceivePackReply.rejection(of: push, reason: reason, messages: [line])
        let record = SecretUseRecord(
            secret: entry.secret, runtime: entry.runtime, upstreamHost: nil, method: method,
            path: SecretPlaceholder.redactedPath(route.remainder), status: 200, upstreamStatus: nil, activity: .refused,
            refusal: refusal, reason: line, surfaces: [], fingerprint: nil, responseBytes: body.count,
            durationMilliseconds: Int((DispatchTime.now().uptimeNanoseconds - started.uptimeNanoseconds) / 1_000_000),
            stage: .complete)
        _ = audit(record)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: \(GitReceivePackReply.contentType)\r\nCache-Control: no-cache\r\n"
            + "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        GatewaySocket.writeAll(client, Array(head.utf8) + body)
    }
}

extension GitHubEdgeScope {
    /// The project's GitHub remote and default branch, read from its
    /// `.git`: `remote "origin"` in `config`, and `refs/remotes/origin/HEAD`.
    /// Unknown parts stay nil; the rules then fall back to `main`/`master`.
    static func read(projectRoot: String) -> GitHubEdgeScope {
        let git = (projectRoot as NSString).appendingPathComponent(".git")
        let config = (try? String(contentsOfFile: (git as NSString).appendingPathComponent("config"), encoding: .utf8)) ?? ""
        let head = try? String(
            contentsOfFile: (git as NSString).appendingPathComponent("refs/remotes/origin/HEAD"), encoding: .utf8)
        return parse(config: config, originHead: head)
    }

    /// Pure half of `read`.
    static func parse(config: String, originHead: String?) -> GitHubEdgeScope {
        var inOrigin = false
        var url: String?
        for raw in config.split(separator: "\n") {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("[") {
                inOrigin = line.replacingOccurrences(of: " ", with: "") == "[remote\"origin\"]"
                continue
            }
            if inOrigin, line.hasPrefix("url") {
                let parts = line.split(separator: "=", maxSplits: 1)
                if parts.count == 2, parts[0].trimmingCharacters(in: .whitespaces) == "url" {
                    url = parts[1].trimmingCharacters(in: .whitespaces)
                }
            }
        }
        let prefix = "ref: refs/remotes/origin/"
        let branch = originHead.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .flatMap { $0.hasPrefix(prefix) ? String($0.dropFirst(prefix.count)) : nil }
        return GitHubEdgeScope(repository: url.flatMap(GitHubRepository.init(remoteURL:)), defaultBranch: branch)
    }
}
