/// Hosts rv knows as developer hosts: package registries, code hosts and
/// agent model APIs. Requests to them pass without a byte count (the key
/// rules still apply where rv holds the key). Matched as the host itself
/// or any subdomain of an entry.
public enum KnownDeveloperHosts {
    public static let suffixes: Set<String> = [
        // Code hosts.
        "github.com", "githubusercontent.com", "githubassets.com", "ghcr.io", "gitlab.com", "bitbucket.org",
        // Package registries.
        "npmjs.org", "npmjs.com", "yarnpkg.com", "pypi.org", "pythonhosted.org", "crates.io", "rubygems.org",
        "golang.org", "go.dev", "maven.org", "gradle.org", "nuget.org", "packagist.org", "hex.pm",
        "pub.dev", "cocoapods.org", "swift.org", "docker.io", "docker.com", "quay.io",
        // Agent model APIs and their sign-in hosts.
        "anthropic.com", "claude.ai", "openai.com", "chatgpt.com", "googleapis.com",
        // OS packages and toolchains.
        "debian.org", "ubuntu.com", "alpinelinux.org", "fedoraproject.org", "rust-lang.org", "nodejs.org",
    ]

    public static func contains(_ host: String) -> Bool {
        var host = host.lowercased()
        if host.hasSuffix(".") { host.removeLast() }
        if suffixes.contains(host) { return true }
        var rest = Substring(host)
        while let dot = rest.firstIndex(of: ".") {
            rest = rest[rest.index(after: dot)...]
            if suffixes.contains(String(rest)) { return true }
        }
        return false
    }
}

/// Bytes a project's boxes have sent to hosts rv hasn't seen (plan piece
/// 4.5). Small requests pass and are logged. The first time the boxes of
/// one project have sent a host more than ``threshold`` bytes, rv asks
/// once; the answer holds for that host for the rest of the project's
/// life. Counting needs no decryption: it is the bytes the proxy relays
/// toward the host, TLS records included.
///
/// A value type: the proxy holds one per project (agents in one project
/// share one VM) and feeds it every relayed write.
public struct UnknownHostUploadMeter: Sendable, Equatable {
    public static let threshold = 256 * 1024

    public enum Answer: Sendable, Equatable {
        case allowed
        case refused
    }

    public enum Event: Sendable, Equatable {
        /// A developer host rv knows: not counted.
        case known
        /// Still under the threshold: pass and log the running total.
        case counting(total: Int)
        /// This write crosses the threshold for the first time: hold it
        /// and ask the user now.
        case askNow(total: Int)
        /// Asked already and not answered: keep holding.
        case awaitingAnswer
        /// The user said yes for this host in this project.
        case allowed
        /// The user said no: refuse.
        case refused
    }

    public let threshold: Int
    public private(set) var sent: [String: Int] = [:]
    public private(set) var asked: Set<String> = []
    public private(set) var answers: [String: Answer] = [:]

    public init(threshold: Int = Self.threshold) {
        self.threshold = threshold
    }

    /// Counts `bytes` sent toward `host` and says what to do with them.
    public mutating func record(host: String, bytes: Int) -> Event {
        let host = host.lowercased()
        guard KnownDeveloperHosts.contains(host) == false else { return .known }
        switch answers[host] {
        case .allowed?: return .allowed
        case .refused?: return .refused
        case nil: break
        }
        if asked.contains(host) { return .awaitingAnswer }
        let total = (sent[host] ?? 0).addingReportingOverflow(max(0, bytes))
        let clamped = total.overflow ? Int.max : total.partialValue
        sent[host] = clamped
        guard clamped > threshold else { return .counting(total: clamped) }
        asked.insert(host)
        return .askNow(total: clamped)
    }

    /// Records the user's answer for `host`. Answers for a host never asked are kept too.
    public mutating func answer(_ answer: Answer, for host: String) {
        let host = host.lowercased()
        answers[host] = answer
        asked.remove(host)
    }

    /// What the user reads when ``Event/askNow(total:)`` fires.
    public static func question(host: String, total: Int) -> String {
        "The box has sent \(total / 1024) KB to \(host), a host rv hasn't seen. Let this project keep sending to it?"
    }
}

/// The one line rv prints when a box tries a destination it has no route
/// to (plan piece 4.6): the local network, or raw ssh. Built only from
/// what the box itself supplied (an address literal it typed, a port), so
/// it tells the box nothing about the host's network or resolver.
public enum EgressNoRoute {
    public static let lan =
        "rv: the box has no route to your local network; run this outside the box, or ask the user to."
    public static let ssh =
        "rv: the box has no raw ssh; use an https remote (rv holds the key), or run this outside the box."

    /// The line for a CONNECT or dial to `host:port`, or nil when neither applies.
    public static func line(host: String, port: Int) -> String? {
        if port == 22 { return ssh }
        return isLocalNetworkLiteral(host) ? lan : nil
    }

    /// A private, shared, link-local or loopback address literal, or an
    /// mDNS `.local` name. Names that merely resolve privately are not
    /// named here (that would tell the box what the host's resolver knows).
    public static func isLocalNetworkLiteral(_ host: String) -> Bool {
        var text = host.lowercased()
        if text.hasPrefix("["), text.hasSuffix("]") { text = String(text.dropFirst().dropLast()) }
        if text.hasSuffix(".local") || text.hasSuffix(".local.") { return true }
        guard let address = parseIPv4(text) ?? parseIPv6(text) else { return false }
        return address.isPublicGlobal == false
    }
}
