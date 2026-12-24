import Foundation
import RVIsolationCore

/// A GitHub repository named by a git remote URL, in any spelling a
/// project's `.git/config` may hold.
public struct GitHubRemote: Sendable, Equatable {
    public let owner: String
    /// Without a trailing `.git`.
    public let repo: String

    public init?(owner: String, repo: String) {
        guard Self.isName(owner), Self.isName(repo) else { return nil }
        self.owner = owner
        self.repo = repo
    }

    /// `https://github.com/o/r(.git)`, `git@github.com:o/r(.git)`,
    /// `ssh://git@github.com[:22]/o/r(.git)` or `git://github.com/o/r`.
    /// Userinfo (a token pasted into the URL) is ignored, never kept.
    /// Nil for any other host or a path that is not exactly `owner/repo`.
    public init?(remoteURL raw: String) {
        let text = raw.trimmingCharacters(in: .whitespaces)
        var path: Substring
        if let range = text.range(of: "://") {
            let scheme = text[..<range.lowerBound].lowercased()
            guard ["https", "ssh", "git"].contains(scheme) else { return nil }
            let rest = text[range.upperBound...]
            guard let slash = rest.firstIndex(of: "/") else { return nil }
            var authority = rest[..<slash]
            if let at = authority.lastIndex(of: "@") { authority = authority[authority.index(after: at)...] }
            let host = authority.split(separator: ":", maxSplits: 1)
            guard host.first?.lowercased() == "github.com" else { return nil }
            if host.count == 2 {
                let port = String(host[1])
                guard (scheme == "ssh" && port == "22") || (scheme == "https" && port == "443") else { return nil }
            }
            path = rest[rest.index(after: slash)...]
        } else {
            // scp form: [user@]github.com:owner/repo
            guard let colon = text.firstIndex(of: ":") else { return nil }
            var host = text[..<colon]
            if let at = host.lastIndex(of: "@") { host = host[host.index(after: at)...] }
            guard host.lowercased() == "github.com" else { return nil }
            path = text[text.index(after: colon)...]
        }
        while path.hasSuffix("/") { path = path.dropLast() }
        if path.hasSuffix(".git") { path = path.dropLast(4) }
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { return nil }
        self.init(owner: String(parts[0]), repo: String(parts[1]))
    }

    /// GitHub's own names: letters, digits, `-`, `_`, `.`; never `.` or `..`.
    static func isName(_ text: String) -> Bool {
        (1...100).contains(text.utf8.count) && text != "." && text != ".."
            && text.utf8.allSatisfy { ($0 >= 48 && $0 <= 57) || ($0 >= 65 && $0 <= 90) || ($0 >= 97 && $0 <= 122)
                || $0 == 45 || $0 == 95 || $0 == 46 }
    }

    public var httpsURL: String { "https://github.com/\(owner)/\(repo).git" }

    /// Every spelling of this remote, longest first so `insteadOf` (longest
    /// prefix wins) maps each to the gateway. The ssh forms are how an ssh
    /// remote becomes https in the box without writing `.git/config`.
    var spellings: [String] {
        let base = ["https://github.com/", "git@github.com:", "ssh://git@github.com/", "git://github.com/"]
        return base.flatMap { ["\($0)\(owner)/\(repo).git", "\($0)\(owner)/\(repo)"] }
    }
}

/// Git in the box (piece 3.4): a GitHub token as a placeholder, scoped by
/// the gateway to this project's one remote. The box's git reaches GitHub
/// only through `http://127.0.0.1:<port>/s/RV_GIT_GITHUB`, whose upstream is
/// `https://github.com/<owner>/<repo>.git`; every spelling of the remote,
/// ssh included, is rewritten there by the box's global gitconfig, so the
/// project's own `.git/config` is never touched.
///
/// Fetch, clone and push. A push is spent only under the GitHub edge rules
/// (plan 4.2), which the box launch turns on for this entry: a push to the
/// default branch or a release tag asks, deleting or force-updating the
/// default branch stops, a feature branch passes and is logged. Where no
/// edge table reads the entry, the gateway refuses `git-receive-pack`.
public enum BoxGitAccess {
    public static let secretName = "RV_GIT_GITHUB"
    public static let baseURLEnv = "RV_GIT_GITHUB_URL"

    /// The delivery for this project's remote. The upstream path pins the
    /// repository and the rules pin smart-HTTP fetch and push on it.
    public static func binding(_ remote: GitHubRemote) -> SecretGatewayBinding? {
        guard let upstream = URL(string: remote.httpsURL) else { return nil }
        let base = "/\(remote.owner)/\(remote.repo).git"
        return SecretGatewayBinding(
            upstream: upstream, baseURLEnv: baseURLEnv, surfaces: [.header],
            allow: [
                .rule(GatewayAccessRule(
                    methods: ["GET"], path: base + "/info/refs", query: ["service": "git-upload-pack"])),
                .rule(GatewayAccessRule(methods: ["POST"], path: base + "/git-upload-pack", query: [:])),
                .rule(GatewayAccessRule(
                    methods: ["GET"], path: base + "/info/refs", query: ["service": "git-receive-pack"])),
                .rule(GatewayAccessRule(methods: ["POST"], path: base + "/git-receive-pack", query: [:])),
            ])
    }

    /// The box's `~/.gitconfig`: identity (no signing: no keys in the box),
    /// the remote rewritten to the gateway, and the placeholder as git's
    /// Basic password on that one URL only.
    public static func gitconfig(
        identity: (name: String?, email: String?), remote: GitHubRemote?, gatewayURL: String?, placeholder: String?
    ) -> String {
        var lines: [String] = []
        if identity.name != nil || identity.email != nil {
            lines.append("[user]")
            if let name = identity.name { lines.append("\tname = \(gitconfigEscape(name))") }
            if let email = identity.email { lines.append("\temail = \(gitconfigEscape(email))") }
        }
        lines += ["[commit]", "\tgpgsign = false", "[tag]", "\tgpgsign = false"]
        if let remote, let gatewayURL, let placeholder {
            let credentials = Data("x-access-token:\(placeholder)".utf8).base64EncodedString()
            lines.append("[url \"\(gatewayURL)\"]")
            for spelling in remote.spellings { lines.append("\tinsteadOf = \(spelling)") }
            lines.append("[http \"\(gatewayURL)\"]")
            lines.append("\textraHeader = Authorization: Basic \(credentials)")
        }
        return lines.joined(separator: "\n") + "\n"
    }
}
